# tests-for: lib/JawnOS/Routes/ public/js/manager/studio/12_export.js public/js/manager/studio/14_audio_file.js public/js/manager/studio/16_bounce.js public/js/manager/studio/17_tools.js lib/JawnOS/Controller/manager_misc9.pm lib/JawnOS/Routes/manager_misc9.pm templates/studio/markup.html.ep t/351-studio-export.t
# covers:    Studio's mix exporter: the Configure controls, the route row and
#            its action, the three formats and the bit-rate clamp, the
#            whole-song render through every output chain into the master rack
#            (played out in node against the real client file), the one WAV
#            upload, the appointment `file` record typed audio and named after
#            the song, and ffmpeg's list argv. Also the selection export's
#            engine-first path: a set-filtered transport song at the plan's
#            gain/pan/inserts with the master box mirrored, falling back to
#            the browser whole-render slice unchanged.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);

# FindBin, not RepoSource or Probe: the pre-push guard materialises a new test
# into a scratch directory, so nothing here may depend on the working directory.
my $root = "$FindBin::Bin/..";

my $markup = read_file("$root/templates/studio/markup.html.ep");
my $export = read_file("$root/public/js/manager/studio/12_export.js");
my $wav    = read_file("$root/public/js/manager/studio/14_audio_file.js");
my $bounce_js = read_file("$root/public/js/manager/studio/16_bounce.js");
my $tools  = read_file("$root/public/js/manager/studio/17_tools.js");
my $code   = read_file("$root/lib/JawnOS/Controller/manager_misc9.pm");

# --- the Configure controls --------------------------------------------------
like($markup, qr/id="studio_export_format"/, 'the export format picker is in Configure');
for my $format (qw(wav mp3 flac)) {
	like($markup, qr/<option value="\Q$format\E"/, "the format picker offers $format");
}
like($markup, qr/id="studio_export_bitrate"/, 'the export bit rate picker is in Configure');
for my $rate (qw(128 192 256 320)) {
	like($markup, qr/<option value="\Q$rate\E"/, "the bit rate picker offers $rate");
}
like($markup, qr/type="checkbox" id="studio_export_master"/,
	'the mastering-rack switch is a checkbox');
like($markup, qr/id="studio_export_master"[^>]*checked/,
	'the mastering rack starts switched on for a mastered bounce');
like($markup, qr/id="studio_export_tracks"/, 'the Export mix button is in Configure');
like($markup, qr/Export mix/, 'the button names the one mixed file');
like($markup, qr/one mixed file named after the song/,
	'the export block describes one file named after the song');
like($markup, qr/id="studio_export_state"[^>]*aria-live="polite"/,
	'the export status is a live region');

# --- the route is registered and its action exists ---------------------------
my $route_text = join '', map { read_file($_) } sort glob("$root/lib/JawnOS/Routes/*.pm");
like(
	$route_text,
	qr/\[\s*44032\s*,\s*'post'\s*,\s*'\/manager\/studio\/export'\s*,\s*'action_44032'\s*\]/,
	'POST /manager/studio/export is registered with its action'
);

require "$root/lib/JawnOS/Domain/Loader.pm";
require "$root/lib/JawnOS/Controller/manager_misc9.pm";
ok(Manager->can('action_44032'), 'the controller defines action_44032');
ok(Manager->can('studio_export_command'), 'the encoder command has its own helper');
ok(Manager->can('studio_export_path'), 'the destination path has its own helper');
ok(Manager->can('studio_export_append'), 'the appointment-file record has its own helper');

# --- format and bit rate -----------------------------------------------------
is(Manager::studio_export_format('mp3'), 'mp3', 'mp3 is a format');
is(Manager::studio_export_format(' FLAC '), 'flac', 'the format is trimmed and lowercased');
is(Manager::studio_export_format('ogg'), undef, 'a word outside wav/mp3/flac is refused');
ok(!defined Manager::studio_export_format(undef), 'a missing format is refused');

is(Manager::studio_export_bitrate('128'), 128, 'a chosen bit rate is kept');
is(Manager::studio_export_bitrate('64'), 64, 'the low edge is kept');
is(Manager::studio_export_bitrate('10'), 64, 'a bit rate below 64 is clamped');
is(Manager::studio_export_bitrate('999'), 320, 'a bit rate above 320 is clamped');
is(Manager::studio_export_bitrate('192.4'), 192, 'a fractional bit rate is rounded');
is(Manager::studio_export_bitrate('fast'), 192, 'a malformed bit rate falls back to 192');
is(Manager::studio_export_bitrate(undef), 192, 'a missing bit rate falls back to 192');

# --- the encoder command is a list, never a shell string ---------------------
my @mp3 = Manager::studio_export_command('/tmp/in file.wav', '/tmp/out.mp3', 'mp3', 192);
is($mp3[0], 'ffmpeg', 'the encoder is ffmpeg');
ok(grep { $_ eq '-nostdin' } @mp3, 'the encoder never reads stdin');
is($mp3[-1], '/tmp/out.mp3', 'the output path is its own argv entry and comes last');

my ($in_at) = grep { $mp3[$_] eq '-i' } 0 .. $#mp3;
is($mp3[$in_at + 1], '/tmp/in file.wav', 'the input path is the separate -i argument');
my ($bitrate_at) = grep { $mp3[$_] eq '-b:a' } 0 .. $#mp3;
is($mp3[$bitrate_at + 1], '192k', 'mp3 carries the chosen bit rate');
ok((grep { $_ eq 'libmp3lame' } @mp3), 'mp3 is libmp3lame');

ok(!(grep { defined $_ && m{[;&|`\$\<\>]} } @mp3),
	'no command element carries a shell operator');
my @spaced = Manager::studio_export_command('/tmp/in file.wav', '/tmp/out file.mp3', 'mp3', 128);
is($spaced[-1], '/tmp/out file.mp3',
	'a space in a path stays one argv entry, not two commands');
ok(!(grep { defined $_ && /(?:^|\s)(?:sh|bash)\s+-c/ } @mp3),
	'the command never opens a shell');
unlike($code, qr/\bsystem\s*\(\s*"|`\s*ffmpeg|ffmpeg[^']*&/,
	'the controller builds no shell command string');

my @wav = Manager::studio_export_command('/tmp/in.wav', '/tmp/out.wav', 'wav', 320);
ok((grep { $_ eq 'pcm_s16le' } @wav), 'wav is plain PCM');
ok(!(grep { $_ eq '-b:a' } @wav), 'wav ignores the bit rate');

my @flac = Manager::studio_export_command('/tmp/in.wav', '/tmp/out.flac', 'flac', 256);
ok((grep { $_ eq 'flac' } @flac), 'flac names its codec');
my ($flac_at) = grep { $flac[$_] eq '-b:a' } 0 .. $#flac;
is($flac[$flac_at + 1], '256k', 'flac carries the chosen bit rate');

# --- the file name stays one component under the studio folder ---------------
my $dir = tempdir(CLEANUP => 1);
my $first = Manager::studio_export_path($dir, 'Bass', 'mp3');
like($first, qr/\Q$dir\E\/Bass\.mp3$/, 'the track name becomes the file name');
open(my $touch, '>', $first) or die "$first: $!";
close $touch;
my $second = Manager::studio_export_path($dir, 'Bass', 'mp3');
like($second, qr/Bass-2\.mp3$/, 'a second export of the same track gets a suffix');

my $spaced = Manager::studio_export_path($dir, 'two words', 'wav');
like($spaced, qr/two%20words\.wav$/, 'a space is percent-encoded, not left as a separator');

my $evil = Manager::studio_export_path($dir, '../../../etc/passwd', 'wav');
like($evil, qr/^\Q$dir\E\//, 'a traversal attempt still lands under the studio folder');
unlike($evil, qr{\.\./}, 'no slash survives the name');

my $empty = Manager::studio_export_path($dir, '', 'wav');
like($empty, qr/Track\.wav$/, 'a nameless track is still a file');

# --- the appointment file record --------------------------------------------
my $files = [];
Manager::studio_export_append($files, '/rec/studio/Bass.mp3', 'abcdefghijklmnop');
is(scalar @{$files}, 1, 'one file record is appended');
is($files->[0]{'type'}, 'audio', 'the exported track is typed audio');
is($files->[0]{'f'}, '/rec/studio/Bass.mp3', 'the record carries the written path');
is($files->[0]{'uuid'}, 'abcdefghijklmnop', 'and its own uuid');
Manager::studio_export_append($files, '/rec/studio/Bass-2.mp3', 'qrstuvwxyzabcdef');
is(scalar @{$files}, 2, 'a second export joins the existing list');
is($files->[0]{'type'}, 'audio', 'the first record is kept');

# --- the controller wires the route to those pieces -------------------------
like($code,
	qr/db_select\('appointments', undef, \{ uuid => \$uuid, type => 'studio' \}\)/,
	'the song row is validated before the upload is stored');
like($code, qr/system\(\@command\)/, 'the encoder runs from a list');
like($code, qr/\$command\[0\] = \$encoder/, 'the resolved encoder is the one that runs');
like($code, qr/studio_export_append\(\$files, \$path/, 'the written path joins the song file list');
like($code, qr/type => 'audio'/, 'the appended record is typed audio');
like($code, qr/file => encode_json\(\$files\), server_time => &subs::rightNow\(\)/,
	'the file update stamps server_time so the encrypter sees the song');
like($code, qr/sub action_44032 \{[\s\S]*?file => encode_json\(\$files\), server_time => &subs::rightNow\(\)[\s\S]*?&subs::file_encrypter\(\{ app => 'studio' \}\)/,
	'the written file is stamped and then sealed on the studio path');
like($code, qr/studio_export_path\(\$folder, \$track, \$format\)/,
	'the track name and format name the file');
like($code, qr/subs::path_name/, 'the name becomes a path component through path_name');
like($code, qr/studio_export_ffmpeg/, 'a missing encoder is refused cleanly');

# --- the client renders the whole song once -----------------------------------
like($export, qr/new OfflineAudioContext\(2,/, 'the mix renders in one stereo OfflineAudioContext');
like($export, qr/async function studioExportMix\(/, 'the whole song is rendered and uploaded once');
like($export, qr/studioBufferToWav\(rendered\)/, 'the rendered buffer becomes a WAV');
like($export, qr/async function studioExportEngineWav\(entries, includeMaster\)/,
	'the mix export tries an engine render first');
like($export, qr/studioBounceEngineRender\(0, span, function \(song\)/,
	'the engine render spans the whole song from zero');
like($export, qr/if \(!includeMaster\) \{ delete song\.master; delete song\.master_values; \}/,
	'the master checkbox still gates the rack on the engine path');
like($export, qr/studioExportDuration\(takes,/, 'the engine span is the offline context span');
like($export, qr/fetch\(engine\.src\)[\s\S]{0,200}new Blob\(\[await response\.arrayBuffer\(\)\]/,
	'the engine WAV is fetched back as the upload blob');
like($export, qr/var wav = await studioExportEngineWav\(entries, includeMaster\);[\s\S]{0,120}if \(!wav\) \{[\s\S]{0,120}studioExportOffline\(entries, includeMaster\)/,
	'the browser render runs only when the engine path yields nothing');
like($export, qr/catch \(e\) \{ engine = null; \}/, 'a failed engine job falls back to the browser render');

# --- the selection export goes through the engine first -----------------------
# The semantic map at the change site names the browser graph it mirrors:
# selected channels only, Out inserts with printed takes dry, fader and pan,
# the mastering rack iff the master box is on, no sends/drums/synth/click.
like($tools, qr/action_44032/, 'the selection export map names the server master field');
like($tools, qr/read but unused server-side/, 'the map says the server only records the master box');
like($tools, qr/engine strips\s*\n\/\/ reset at the seek/, 'the map carries the tails-at-the-start argument');
unlike($tools, qr/Deliberately browser-only/, 'the selection export is no longer browser-only by design');

like($tools, qr/async function studioSelectionExportEngineWav\(entries, sel, includeMaster\)/,
	'the selection tries an engine render first');
my ($sel_engine) = $tools =~ /async function studioSelectionExportEngineWav\(entries, sel, includeMaster\) \{(.*?)\n\}/s;
ok(defined $sel_engine, 'the selection engine helper is found');
$sel_engine = '' unless defined $sel_engine;
like($sel_engine, qr/studioBounceEngineRender\(sel\.start, sel\.end - sel\.start,/,
	'the engine renders exactly the selection span');
like($sel_engine, qr/studioBounceEngineSelectionSong\(channels, includeMaster\)/,
	'the selected channels and the master box ride the song builder');
like($sel_engine, qr/fetch\(engine\.src\)[\s\S]{0,200}new Blob\(\[await response\.arrayBuffer\(\)\], \{ type: 'audio\/wav' \}\)/,
	'the engine WAV is fetched back as the upload blob');
like($sel_engine, qr/if \(e && e\.cancelled\) \{ throw e; \}/,
	'a cancelled engine job does not fall back into a second render');
like($sel_engine, qr/if \(!engine \|\| !engine\.src\) \{ return null; \}/,
	'a refused or empty engine job yields the browser render');

my ($sel_blocked) = $tools =~ /function studioSelectionExportEngineBlocked\(entries, sel, includeMaster\) \{(.*?)\n\}/s;
ok(defined $sel_blocked, 'the browser-only guard is found');
$sel_blocked = '' unless defined $sel_blocked;
like($sel_blocked, qr/state != 'rec' && state != 'play' && state != 'loop'/,
	'an unarmed selected channel stays on the browser path');
like($sel_blocked, qr/c\.mute \|\| \(anySolo && !c\.solo\)/,
	'a muted or solo-silenced selected channel stays on the browser path');
like($sel_blocked, qr/studioSelectionEffectEngineBlocked\(ins\.name\)/,
	'a live browser-only or Loop insert stays on the browser path');
like($sel_blocked, qr/plan\.blocked > 0/,
	'a blocked plan (a video take refuses the whole song) stays browser');
like($sel_blocked, qr/clip\.fade_in[\s\S]{0,80}clip\.fade_out/,
	'a baked crossfade stays on the browser path');
like($sel_blocked, qr/liveInserts\[m\] && takes\.some/,
	'effect audio begun before the selection stays browser, for its tail');
like($sel_blocked, qr/masterLive && takes\.some/,
	'mastered audio begun before the selection stays browser, for its tail');

my ($sel_export) = $tools =~ /async function studioSelectionExport\(\) \{(.*?)\n\}/s;
ok(defined $sel_export, 'the selection export is found');
$sel_export = '' unless defined $sel_export;
like($sel_export, qr/var wav = await studioSelectionExportEngineWav\(entries, sel, includeMaster\);[\s\S]{0,80}if \(!wav\) \{/,
	'the engine WAV is tried before any browser render');
like($sel_export, qr/if \(!wav\) \{[\s\S]{0,120}studioExportOffline\(entries, includeMaster\)/,
	'the browser render runs only when the engine path yields nothing');
like($sel_export, qr/studioSelectionSlice\(offline\.ctx, rendered, sel\.start, sel\.end\)/,
	'the browser fallback still slices the whole-song render');
like($sel_export, qr/var destination = \(take\.printed && input\.dry\) \? input\.dry : input\.input;/,
	'the browser fallback still schedules a printed take dry');
like($sel_export, qr/form\.append\('name', name \+ ' selection'\)/,
	'the fallback posts under the same selection name');
like($sel_export, qr/form\.append\('master', includeMaster \? '1' : '0'\)/,
	'the master box still rides the POST either way');
like($sel_export, qr/There are no takes in the selection to export\./,
	'an empty selection still says so before any render');
like($sel_export, qr/Selection attached\./, 'a finished selection export still says so');

# The set filter lives with the bounce builder it generalizes. Export keeps
# the plan's gain/pan/inserts; only the bounce normalizes to unity/centre.
my ($filter_song) = $bounce_js =~ /function studioBounceEngineFilterSong\(song, channels, normalize\) \{(.*?)\n\}/s;
ok(defined $filter_song, 'the shared channel-set filter is found');
$filter_song = '' unless defined $filter_song;
like($filter_song, qr/keep\[Number\(clip\.channel\)\]/,
	'only clips on a kept channel ride the filtered song');
like($filter_song, qr/if \(normalize\) \{\s*\n\s*song\.clips\.forEach\(function \(clip\) \{ clip\.gain = 1; clip\.pan = 0; \}\);/,
	'unity/centre normalisation is gated to the bounce');
my ($sel_song) = $bounce_js =~ /function studioBounceEngineSelectionSong\(channels, includeMaster\) \{(.*?)\n\}/s;
ok(defined $sel_song, 'the selection export song builder is found');
$sel_song = '' unless defined $sel_song;
like($sel_song, qr/studioBounceEngineFilterSong\(song, channels, false\)/,
	'the export filter keeps the plan gain/pan (no normalisation)');
unlike($sel_song, qr/clip\.gain = 1/, 'the export builder never resets clip gain to unity');
unlike($sel_song, qr/clip\.pan = 0/, 'the export builder never recentres clip pan');
like($sel_song, qr/!clip\.stream/, 'a stream clip drops, as a video take drops in the browser');
like($sel_song, qr/delete song\.synth_clips;/, 'synth voices do not ride a selection export');
like($sel_song, qr/delete song\.drums;/, 'the drums chart does not ride a selection export');
like($sel_song, qr/delete song\.sends;/, 'sends do not ride a selection export');
like($sel_song, qr/song\.gain = 0;/, 'no click rides a selection export');
like($sel_song, qr/if \(!includeMaster\) \{[\s\S]{0,120}delete song\.master;[\s\S]{0,40}delete song\.master_values;/,
	'the master rack rides only when the master box is on');
my ($chan_song) = $bounce_js =~ /function studioBounceEngineChannelSong\(ch\) \{(.*?)\n\}/s;
ok(defined $chan_song, 'the channel bounce builder is still found');
$chan_song = '' unless defined $chan_song;
like($chan_song, qr/studioBounceEngineFilterSong\(song, \[ch\], true\)/,
	'the selection bounce still filters with normalisation');

like($export, qr/c\.outInserts\) \|\| \[\]/, 'a song without an output chain passes through');
like($export, qr/studioMasterChain\(off\)/, 'the mastering rack is built on the offline context');
like($export, qr/studioMasterSave\(\)/, 'the rack comes from the song, not a second copy');
like($export, qr/decodeAudioData/, 'a take without a buffer is decoded from its source');
like($export, qr/indexOf\('video'\)/, 'a video encoding is skipped');
like($export, qr/fetch\('\/manager\/studio\/export'/, 'the WAV is posted to the export route');
like($export, qr/form\.append\('name', songName\)/, 'the upload is named after the song');
like($export, qr/form\.append\('audio', wav, songName \+ '\.wav'\)/,
	'the one upload is named after the song');
like($export, qr/#studio_export_state/, 'progress is written to the live status');

my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is needed to render the export path', 1 unless $node && -x $node;

	my $harness = <<'NODE';
const fs = require('fs');
const vm = require('vm');

const source = fs.readFileSync(process.argv[2], 'utf8');
const results = [];
function check(ok, name, detail) {
	results.push({ ok: !!ok, name: name, detail: detail === undefined ? '' : String(detail) });
}

// --- a jQuery-lite over a fake Configure ------------------------------------
const ui = {
	'#studio': { uuid: 'song-1', name: 'Song One' },
	'#studio_export_format': 'mp3',
	'#studio_export_bitrate': '192',
	'#studio_export_master': false,
	'#studio_export_state': ''
};
const cache = {};
const stateTexts = [];
let connections = [];
const calls = {
	contexts: [], inserts: [], sources: [], wavs: [], forms: [], fetches: [],
	masterBuilt: 0, lastMaster: null
};

function element(sel) {
	if (cache[sel]) { return cache[sel]; }
	const el = {
		length: 1,
		_value: ui[sel],
		attr: function (name) {
			const song = ui['#studio'] || {};
			return song[name];
		},
		val: function (value) {
			if (value !== undefined) { this._value = value; return this; }
			return this._value === undefined ? '' : this._value;
		},
		prop: function (name) {
			if (sel === '#studio_export_master') { return !!ui['#studio_export_master']; }
			return undefined;
		},
		is: function () { return !!ui['#studio_export_master']; },
		text: function (text) {
			if (text !== undefined) {
				this._value = String(text);
				stateTexts.push(this._value);
				return this;
			}
			return this._value === undefined ? '' : this._value;
		}
	};
	cache[sel] = el;
	return el;
}

function $(sel) {
	if (typeof sel !== 'string') {
		return { on: function () { return this; } };
	}
	return element(sel);
}
$.each = function (obj, fn) {
	Object.keys(obj || {}).forEach(function (key) { fn(key, obj[key]); });
};

function node(kind) {
	return {
		kind: kind,
		connect: function (target) {
			connections.push({ from: this, to: target });
			return target;
		}
	};
}

function OfflineAudioContext(channels, frames, rate) {
	this.numberOfChannels = channels;
	this.length = frames;
	this.sampleRate = rate;
	this.destination = node('destination');
	this.gains = [];
	this.panners = [];
	calls.contexts.push(this);
}
OfflineAudioContext.prototype.createGain = function () {
	const gain = node('gain');
	gain.gain = { value: 1 };
	this.gains.push(gain);
	return gain;
};
OfflineAudioContext.prototype.createStereoPanner = function () {
	const pan = node('pan');
	pan.pan = { value: 0 };
	this.panners.push(pan);
	return pan;
};
OfflineAudioContext.prototype.createBufferSource = function () {
	const ctx = this;
	const source = node('source');
	source.start = function (when, offset, duration) {
		calls.sources.push({ ctx: ctx, when: when, offset: offset, duration: duration });
	};
	return source;
};
OfflineAudioContext.prototype.decodeAudioData = async function () {
	return { duration: 1, decoded: true };
};
OfflineAudioContext.prototype.startRendering = async function () {
	return { rendered: true, from: this };
};

function studioInsert(off, name) {
	const ins = {
		name: name,
		input: node('insert-in'),
		output: node('insert-out'),
		values: {},
		bypassed: false,
		set: function (control, value) { this.values[control] = value; },
		setBypass: function (on) { this.bypassed = !!on; }
	};
	calls.inserts.push(ins);
	return ins;
}

function masterInsert(name) {
	return {
		name: name,
		input: node('master-in'),
		output: node('master-out'),
		values: {},
		bypassed: true,
		_set: false,
		set: function (control, value) { this.values[control] = value; },
		setBypass: function (on) { this.bypassed = !!on; this._set = true; }
	};
}

function studioMasterChain(off) {
	calls.masterBuilt++;
	const comp = masterInsert('master_comp');
	const eq = masterInsert('master_eq');
	calls.lastMaster = {
		input: node('master-input'),
		output: node('master-output'),
		inserts: [comp, eq],
		insertByName: { master_comp: comp, master_eq: eq },
		comp: comp,
		eq: eq
	};
	return calls.lastMaster;
}

function studioMasterSave() {
	return [
		{ name: 'master_comp', on: true, controls: { thresh: '-12' } },
		{ name: 'master_eq', on: false, controls: { low: '3' } }
	];
}

function studioBufferToWav(buffer) {
	calls.wavs.push(buffer);
	return { wav: true, type: 'audio/wav' };
}

function studioFaderUnityPosition() { return 87.5; }
var studioFaderK = Math.log(0.5) / Math.log(0.75 / 0.875);
function studioFaderGain(position) {
	const n = parseFloat(position);
	const p = isNaN(n) ? 87.5 : Math.max(0, Math.min(100, n));
	const x = p / 100;
	if (x <= 0) { return 0; }
	if (x <= 0.875) { return Math.pow(x / 0.875, studioFaderK); }
	return Math.pow(10, ((x - 0.875) / 0.125) * 6 / 20);
}

function studioKnobNumber(value, fallback) {
	const n = parseFloat(value);
	return isNaN(n) ? fallback : n;
}

function studioContext() {
	return { sampleRate: 48000 };
}

function FormData() { this.entries = []; }
FormData.prototype.append = function (key, value, filename) {
	this.entries.push([key, value, filename]);
};

async function fetch(url, options) {
	calls.fetches.push(url);
	if (options && options.method === 'POST') {
		const fields = {};
		options.body.entries.forEach(function (entry) {
			fields[entry[0]] = entry[1];
			if (entry[2] !== undefined) { fields[entry[0] + '__filename'] = entry[2]; }
		});
		calls.forms.push(fields);
		if (ui.__serverError) {
			const sentence = ui.__serverError;
			return { ok: false, status: 500, json: async function () { return { ok: 0, error: sentence }; } };
		}
		return { ok: true, status: 200, json: async function () {
			return { ok: 1, file: '/out', name: 'x', format: 'mp3' };
		} };
	}
	return { ok: true, status: 200, arrayBuffer: async function () { return new ArrayBuffer(8); } };
}

const sandbox = {
	document: {},
	mixer: {},
	OfflineAudioContext: OfflineAudioContext,
	FormData: FormData,
	fetch: fetch,
	studioContext: studioContext,
	studioInsert: studioInsert,
	studioMasterChain: studioMasterChain,
	studioMasterSave: studioMasterSave,
	studioBufferToWav: studioBufferToWav,
	studioFaderGain: studioFaderGain,
	studioKnobNumber: studioKnobNumber,
	'$': $
};

vm.runInNewContext(
	source + '\n;globalThis.__studioExport = {'
		+ ' tracks: studioExportTracks,'
		+ ' channels: studioExportChannels,'
		+ ' duration: studioExportDuration,'
		+ ' schedule: studioExportSchedule,'
		+ ' format: studioExportFormat,'
		+ ' bitrate: studioExportBitrate'
		+ ' };',
	sandbox,
	{ filename: '12_export.js' }
);
const api = sandbox.__studioExport;

function reset() {
	Object.keys(cache).forEach(function (key) { delete cache[key]; });
	stateTexts.length = 0;
	connections = [];
	calls.contexts.length = 0;
	calls.inserts.length = 0;
	calls.sources.length = 0;
	calls.wavs.length = 0;
	calls.forms.length = 0;
	calls.fetches.length = 0;
	calls.masterBuilt = 0;
	calls.lastMaster = null;
	ui.__serverError = null;
	ui['#studio_export_state'] = '';
}

function buffer(duration) { return { duration: duration }; }

function scenarioOne() {
	ui['#studio'] = { uuid: 'song-1', name: 'Song One' };
	ui['#studio_export_format'] = 'mp3';
	ui['#studio_export_bitrate'] = '192';
	ui['#studio_export_master'] = false;
	ui['#studio_export_state'] = '';
	ui['.studio_track_name[channel="1"]'] = 'Bass';
	ui['.studio_track_name[channel="2"]'] = 'Drums';
	ui['.channel_volume[channel="1"]'] = '75';
	ui['.channel_volume[channel="2"]'] = '87.5';
	ui['.knob_control[channel="1"][control="pan"]'] = '50';
	ui['.knob_control[channel="2"][control="pan"]'] = '100';
	reset();
	sandbox.mixer = {
		time: { duration: 0 },
		'1': {
			media: { out: [
				{ startTime: 0, duration: 2, offset: 0.5, buffer: buffer(5) },
				{ startTime: 2, duration: 2, offset: 0, buffer: buffer(2) },
				{ startTime: 0, duration: 9, status: 'recording', buffer: buffer(9) },
				{ startTime: 0, duration: 9, encoding: 'video/webm', buffer: buffer(9) }
			] },
			outInserts: [ { name: 'reverb', values: { mix: '30', model: '2' }, bypassed: false } ]
		},
		'2': { media: { out: [ { startTime: 0, duration: 1, src: '/take-b.wav' } ] } }
	};
}

function scenarioTwo() {
	ui['#studio'] = { uuid: 'song-1', name: 'Song One' };
	ui['#studio_export_master'] = true;
	ui['.studio_track_name[channel="1"]'] = 'Bass';
	ui['.studio_track_name[channel="2"]'] = 'Drums';
	ui['.channel_volume[channel="1"]'] = '100';
	ui['.channel_volume[channel="2"]'] = '50';
	ui['.knob_control[channel="1"][control="pan"]'] = '50';
	ui['.knob_control[channel="2"][control="pan"]'] = '0';
	reset();
	sandbox.mixer = {
		time: { duration: 0 },
		'1': { media: { out: [ { startTime: 0, duration: 1, buffer: buffer(1) } ] } },
		'2': { media: { out: [ { startTime: 0, duration: 1, buffer: buffer(1) } ] } }
	};
}

(async function () {
	// --- one render for the whole song, through every track's own chain -----
	scenarioOne();
	await api.tracks();

	check(calls.contexts.length === 1, 'one OfflineAudioContext for the whole song', calls.contexts.length);
	check(calls.contexts[0] && calls.contexts[0].numberOfChannels === 2, 'the render is stereo');
	check(calls.contexts[0] && calls.contexts[0].sampleRate === 48000, 'the live sample rate is used');
	check(calls.contexts[0] && calls.contexts[0].length === 192000,
		'the render length is the last take end across every track (4s at 48k)',
		calls.contexts[0] && calls.contexts[0].length);

	check(calls.inserts.length === 1, 'the output chain is built once for the one track that has one');
	const ins = calls.inserts[0];
	check(ins && ins.name === 'reverb', 'the chain insert is the song\'s effect');
	check(ins && ins.values.mix === '30' && ins.values.model === '2', 'every stored value is applied');
	check(ins && ins.bypassed === false, 'the stored footswitch is applied');
	check(connections.some(function (c) { return ins && c.to === ins.input; }),
		'the chain feeds the insert');
	check(connections.some(function (c) { return ins && c.from === ins.output && c.to.kind === 'gain'; }),
		'the insert output reaches the fader');
	check(calls.contexts[0].gains.length === 4,
		'a track without outInserts still gets its pass-through input and fader');

	check(Math.abs(calls.contexts[0].gains[1].gain.value - 0.5) < 1e-9, 'the channel fader taper puts -6 dB at three quarters');
	check(Math.abs(calls.contexts[0].gains[3].gain.value - 1) < 1e-9, 'the second channel keeps unity at 87.5');
	check(calls.contexts[0].panners[0].pan.value === 0, 'pan 50 is centre');
	check(calls.contexts[0].panners[1].pan.value === 1, 'pan 100 is hard right');
	check(connections.filter(function (c) { return c.to.kind === 'destination'; }).length === 2,
		'with the master rack off, both channels sum straight to the destination');

	const ctx0 = calls.contexts[0];
	const started = calls.sources.filter(function (s) { return s.ctx === ctx0; });
	check(started.length === 3,
		'every live take of every channel is scheduled, not the recording or the video', started.length);
	check(started[0] && started[0].when === 0 && started[0].offset === 0.5 && started[0].duration === 2,
		'a take plays at its song position and its own offset');
	check(started[1] && started[1].when === 2 && started[1].offset === 0 && started[1].duration === 2,
		'the next take keeps its position');
	check(calls.fetches.indexOf('/take-b.wav') !== -1, 'a take without a buffer is fetched');
	check(calls.sources.filter(function (s) { return s.ctx === ctx0; }).length === 3,
		'the decoded take is scheduled into its own channel');

	check(calls.wavs.length === 1, 'the whole song is encoded as one WAV', calls.wavs.length);
	check(calls.wavs[0] && calls.wavs[0].rendered === true, 'the WAV is made from the rendered buffer');

	check(calls.forms.length === 1, 'one upload for the whole mix', calls.forms.length);
	const form = calls.forms[0] || {};
	check(form.uuid === 'song-1', 'the upload names the saved song');
	check(form.name === 'Song One', 'the mix is named after the song');
	check(form.format === 'mp3', 'the chosen format is sent');
	check(form.bitrate === '192', 'the chosen bit rate is sent');
	check(form.master === '0', 'the master switch is sent as off');
	check(form.audio__filename === 'Song One.wav', 'the WAV upload is named after the song');

	check(stateTexts[0] === 'Rendering the mix\u2026', 'progress says the mix is rendering', stateTexts[0]);
	check(stateTexts[stateTexts.length - 1] === 'Mix attached.',
		'the last line says the mix was attached', stateTexts[stateTexts.length - 1]);

	// --- the mastering rack --------------------------------------------------
	scenarioTwo();
	await api.tracks();

	check(calls.masterBuilt === 1, 'the master rack is built once on the offline context');
	const master = calls.lastMaster || {};
	check(master.comp && master.comp.values.thresh === '-12', 'the rack\'s controls are restored');
	check(master.comp && master.comp._set && master.comp.bypassed === false, 'an effect that is on stays on');
	check(master.eq && master.eq.bypassed === true, 'an effect that is off stays bypassed');
	check(connections.filter(function (c) { return c.from.kind === 'pan' && c.to === master.input; }).length === 2,
		'both channel outputs sum into the master rack');
	check(connections.some(function (c) { return c.from === master.output && c.to.kind === 'destination'; }),
		'the master rack reaches the destination');
	check((calls.forms[0] || {}).master === '1', 'the master switch is sent as on');

	// --- an unsaved song cannot be filed ------------------------------------
	scenarioOne();
	ui['#studio'] = { uuid: '', name: '' };
	reset();
	await api.tracks();
	check(calls.contexts.length === 0, 'an unsaved song renders nothing', calls.contexts.length);
	check(stateTexts[stateTexts.length - 1] === 'Save the song before exporting its mix.',
		'the status says the song must be saved first', stateTexts[stateTexts.length - 1]);

	// --- a server refusal is shown, not hidden ------------------------------
	scenarioTwo();
	ui['#studio_export_master'] = false;
	reset();
	ui.__serverError = 'the audio encoder is not installed';
	await api.tracks();
	const refused = stateTexts[stateTexts.length - 1] || '';
	check(/^The export failed\./.test(refused), 'a failure is reported as a failed export', refused);
	check(refused.indexOf('the audio encoder is not installed') !== -1, 'the server error is shown', refused);

	// --- a looping take wraps to the song end ------------------------------
	reset();
	const loopCtx = new OfflineAudioContext(2, 100, 44100);
	api.schedule(loopCtx, node('dest'),
		{ startTime: 0, duration: 1, loop: true, offset: 0.25 }, buffer(2), 3.5);
	const wraps = calls.sources;
	check(wraps.length === 4, 'a one-second loop fills three and a half seconds', wraps.length);
	check(wraps.map(function (s) { return s.when; }).join(',') === '0,1,2,3',
		'the loop wraps on its own length', wraps.map(function (s) { return s.when; }).join(','));
	check(wraps.every(function (s) { return s.offset === 0.25; }),
		'each wrap returns to the take in-point');
	check(wraps[wraps.length - 1].duration === 0.5, 'the last pass is cut at the song end');

	// --- the length and the pickers ----------------------------------------
	check(api.duration([ { startTime: 0, duration: 2 }, { startTime: 5, duration: 1 } ], 4) === 6,
		'the last take end wins when it is later than the song');
	check(api.duration([], 0) === 0.1, 'an empty render is still one tenth of a second');

	ui['#studio_export_format'] = 'FLAC';
	reset();
	check(api.format() === 'flac', 'the format is read case-insensitively');
	ui['#studio_export_format'] = 'ogg';
	reset();
	check(api.format() === 'wav', 'an unknown format falls back to wav');

	ui['#studio_export_bitrate'] = '500';
	reset();
	check(api.bitrate() === 320, 'the bit rate is clamped at 320');
	ui['#studio_export_bitrate'] = '1';
	reset();
	check(api.bitrate() === 64, 'the bit rate is clamped at 64');
	ui['#studio_export_bitrate'] = 'fast';
	reset();
	check(api.bitrate() === 192, 'a malformed bit rate falls back to 192');

	const failed = results.filter(function (row) { return !row.ok; });
	results.forEach(function (row) {
		console.log((row.ok ? 'PASS ' : 'FAIL ') + row.name + (row.ok ? '' : ' :: ' + row.detail));
	});
	if (!results.length) { console.log('FAIL the harness ran no checks'); }
	process.exit(0);
})().catch(function (error) {
	console.log('FAIL the harness ran :: ' + (error && error.stack ? error.stack : error));
	process.exit(0);
});
NODE

	my $dir = tempdir(CLEANUP => 1);
	my $harness_path = "$dir/export-harness.js";
	write_file($harness_path, $harness);

	open(my $pipe, '-|', $node, $harness_path, "$root/public/js/manager/studio/12_export.js")
		or die "node: $!";
	my @lines = <$pipe>;
	close $pipe;

	my @checks = grep { /^(?:PASS|FAIL) / } @lines;
	ok(scalar(@checks) > 0, 'the node harness reported its checks')
		or diag(join '', @lines);
	for my $line (@checks) {
		chomp $line;
		my ($verdict, $name, $detail) = $line =~ /^(PASS|FAIL) (.+?)(?: :: (.*))?\z/;
		ok(($verdict // '') eq 'PASS', $name // $line) or diag($detail // '');
	}
}

done_testing();
