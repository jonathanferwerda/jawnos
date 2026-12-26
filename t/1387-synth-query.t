# tests-for: lib/JawnOS/Domain/GuideSynth.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help.pl public/js/manager/help.js public/js/manager/synth_presets.js
# covers:    statements a normal person would use on the Synth preset
#           library: 94 reads against a fixture library (status,
#           counts, families, one family's sounds, sounds matching
#           words, one sound read whole, one sound's named controls
#           preset by preset, all its knobs, and the edges), spot
#           checks against the real public/js/manager/synth_presets.js
#           (240 sounds, 12 instruments, base and override values,
#           a plucked sound's missing filter), and 9 commands (preset
#           select, named control sets in and out of range, volume,
#           studio and playback shapes declining in synth_intent_plan
#           because no staged synth action exists to invent one, plus
#           a neighbouring music command still planning its own).
#           Plus declaration, route, controller, browser branch and
#           read-verb maps. The open Synth window's chosen sound has
#           no server source and declines.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my ($fh, $dbfile) = tempfile('jawnos-synthq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };

my $device = &subs::device_setter();
my $now    = ts(2026, 11, 7, 12, 0, 0);
$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
	'clock_timezone', 'UTC', 'misc', $device, 'set-clock-zone', $now);
local *subs::rightNow = sub { $now };

# A fixture preset library in the real file's own format, with values
# the statements below pin exactly (base values, overrides, a plucked
# family with no filter at all).
my $fixture_js = <<'JS';
// fixture synth preset library
window.jawnosSynthFamilies = [
	{
		name: 'Testing Piano',
		base: {
			engine: 'subtractive', wave: 'piano', noise: 0.1, voices: 20,
			osc: [{ octave: 0, detune: 0, level: 1.0 }, { octave: 0, detune: 4, level: 0.5 }],
			filter: { type: 'lowpass', cutoff: 3000, q: 1.5, env: 0.4, keytrack: 0.3 },
			amp: { a: 0.004, d: 2.6, s: 0.0, r: 0.5 },
			fenv: { a: 0.002, d: 1.4, s: 0.0, r: 0.4 },
			lfo: { rate: 0, pitch: 0, cutoff: 0, amp: 0 }
		},
		presets: [
			['Testing Grand', {}],
			['Bright Testing', { 'filter.cutoff': 5000, drive: 0.2 }],
			['Soft Testing', { 'filter.cutoff': 2000, 'osc2.detune': -6, 'amp.a': 0.09 }]
		]
	},
	{
		name: 'Testing Pluck',
		base: {
			engine: 'pluck', damping: 0.5, brightness: 0.6, voices: 24,
			amp: { a: 0.001, d: 1.6, s: 0.0, r: 0.35 },
			lfo: { rate: 0, pitch: 0, cutoff: 0, amp: 0 }
		},
		presets: [
			['Testing Pluck', { damping: 0.3, brightness: 0.45 }],
			['Testing Guitar', { 'amp.d': 2.2 }]
		]
	}
];
JS
my ($ffh, $ffile) = tempfile('jawnos-synth-fixture-XXXXXX', TMPDIR => 1, UNLINK => 1, SUFFIX => '.js');
print $ffh $fixture_js;
close $ffh;

subs::preload('_guide_synth_library_file');
my @reads;
sub read_case {
	my ($label, $args, $expect) = @_;
	push @reads, [$label, $args, $expect];
}

{
	local *subs::_guide_synth_library_file = sub { $ffile };

	# status, counts, families (4 statements)
	read_case('Library status?', { mode => 'status' }, qr/Synth library: 5 sounds in 2 instruments, Testing Piano to Testing Pluck; first sound Testing Grand\./);
	read_case('Summary mode?', { mode => 'summary' }, qr/5 sounds in 2 instruments/);
	read_case('Counts?', { mode => 'counts' }, qr/2 instruments, 5 sounds: Testing Piano 3; Testing Pluck 2\./);
	read_case('Families?', { mode => 'families' }, qr/Synth instruments: Testing Piano \(3\); Testing Pluck \(2\)\./);

	# one family's sounds (4)
	read_case('Sounds in Testing Piano?', { mode => 'family', family => 'Testing Piano' }, qr/The Testing Piano instrument has 3 sounds: Testing Grand; Bright Testing; Soft Testing\./);
	read_case('Sounds in Testing Pluck?', { mode => 'family', family => 'Testing Pluck' }, qr/The Testing Pluck instrument has 2 sounds: Testing Pluck; Testing Guitar\./);
	read_case('Family, partial name?', { mode => 'family', family => 'piano' }, qr/has 3 sounds: Testing Grand/);
	read_case('Family, substring name?', { mode => 'family', family => 'pluck' }, qr/The Testing Pluck instrument has 2 sounds/);

	# sounds matching words (6)
	read_case('Sounds matching testing?', { mode => 'presets', q => 'testing' }, qr/Synth sounds matching testing \(5\): Testing Grand \(Testing Piano\)/);
	read_case('Sounds matching grand?', { mode => 'presets', q => 'grand' }, qr/matching grand \(1\): Testing Grand/);
	read_case('Sounds matching nothing?', { mode => 'presets', q => 'zzznope' }, qr/No Synth sound matches zzznope\./);
	read_case('First sounds, no words?', { mode => 'presets', count => 2 }, qr/Synth sounds \(5\): Testing Grand \(Testing Piano\); Bright Testing \(Testing Piano\); and 3 more\./);
	read_case('Sounds matching in one family?', { mode => 'presets', q => 'testing', family => 'Testing Pluck' }, qr/matching testing \(2\): Testing Pluck/);
	read_case('All sounds, big count?', { mode => 'presets', count => 50 }, qr/Testing Guitar \(Testing Pluck\)\./);

	# one named sound: summary, named controls, extra fields, all knobs,
	# preset by preset (5 summaries + 43 controls + 13 extra + 5 knobs)
	my %summary = (
		'Testing Grand' => qr/Testing Grand \(Testing Piano\): subtractive voice, piano waveform, 20 voices, lowpass filter at 3000\./,
		'Bright Testing' => qr/Bright Testing \(Testing Piano\): subtractive voice, piano waveform, 20 voices, lowpass filter at 5000\./,
		'Soft Testing' => qr/Soft Testing \(Testing Piano\): subtractive voice, piano waveform, 20 voices, lowpass filter at 2000\./,
		'Testing Pluck' => qr/Testing Pluck \(Testing Pluck\): pluck voice, 24 voices\./,
		'Testing Guitar' => qr/Testing Guitar \(Testing Pluck\): pluck voice, 24 voices\./,
	);
	my %controls = (
		'Testing Grand' => {
			'filter cutoff' => '3000 (knob 71 of 100)', 'resonance' => '1.5 (knob 8 of 100)',
			'filter envelope' => '0.4 (knob 40 of 100)', 'attack' => '0.004 (knob 3 of 100)',
			'decay' => '2.6 (knob 80 of 100)', 'sustain' => '0 (knob 0 of 100)',
			'release' => '0.5 (knob 35 of 100)', 'detune' => '4 (knob 60 of 100)',
			'lfo rate' => '0 (knob 0 of 100)',
		},
		'Bright Testing' => {
			'filter cutoff' => '5000 (knob 79 of 100)', 'resonance' => '1.5 (knob 8 of 100)',
			'filter envelope' => '0.4 (knob 40 of 100)', 'attack' => '0.004 (knob 3 of 100)',
			'decay' => '2.6 (knob 80 of 100)', 'sustain' => '0 (knob 0 of 100)',
			'release' => '0.5 (knob 35 of 100)', 'detune' => '4 (knob 60 of 100)',
			'drive' => '0.2 (knob 20 of 100)',
		},
		'Soft Testing' => {
			'filter cutoff' => '2000 (knob 64 of 100)', 'resonance' => '1.5 (knob 8 of 100)',
			'filter envelope' => '0.4 (knob 40 of 100)', 'attack' => '0.09 (knob 17 of 100)',
			'decay' => '2.6 (knob 80 of 100)', 'sustain' => '0 (knob 0 of 100)',
			'release' => '0.5 (knob 35 of 100)', 'detune' => '-6 (knob 35 of 100)',
			'lfo rate' => '0 (knob 0 of 100)',
		},
		'Testing Pluck' => {
			'damping' => '0.3.', 'brightness' => '0.45.', 'attack' => '0.001 (knob 0 of 100)',
			'decay' => '1.6 (knob 63 of 100)', 'sustain' => '0 (knob 0 of 100)',
			'release' => '0.35 (knob 29 of 100)', 'lfo rate' => '0 (knob 0 of 100)',
			'filter cutoff' => 'has no filter cutoff - it is a pluck voice.',
		},
		'Testing Guitar' => {
			'damping' => '0.5.', 'brightness' => '0.6.', 'attack' => '0.001 (knob 0 of 100)',
			'decay' => '2.2 (knob 74 of 100)', 'sustain' => '0 (knob 0 of 100)',
			'release' => '0.35 (knob 29 of 100)', 'lfo rate' => '0 (knob 0 of 100)',
			'filter cutoff' => 'has no filter cutoff - it is a pluck voice.',
		},
	);
	my %extra = (
		'Testing Grand' => { 'waveform' => 'piano.', 'voice count' => '20.', 'voice engine' => 'subtractive.' },
		'Bright Testing' => { 'waveform' => 'piano.', 'voice count' => '20.', 'voice engine' => 'subtractive.' },
		'Soft Testing' => { 'waveform' => 'piano.', 'voice count' => '20.', 'voice engine' => 'subtractive.' },
		'Testing Pluck' => { 'voice count' => '24.', 'voice engine' => 'pluck.' },
		'Testing Guitar' => { 'voice count' => '24.', 'voice engine' => 'pluck.' },
	);
	foreach my $name (sort keys %summary) {
		read_case("$name read whole?", { mode => 'preset', preset => $name }, $summary{$name});
		foreach my $control (sort keys %{ $controls{$name} }) {
			my $label = $control eq 'detune' ? 'second oscillator detune'
				: $control eq 'lfo rate' ? 'LFO rate' : $control;
			my $expect = quotemeta($controls{$name}->{$control});
			$expect = qr/\Q$name\E \Q$label\E: $expect/
				if $controls{$name}->{$control} =~ /knob/ || $control eq 'damping' || $control eq 'brightness';
			$expect = qr/\Q$name\E $expect/ if $controls{$name}->{$control} =~ /has no/;
			read_case("$name $control?", { mode => 'control', preset => $name, control => $control }, $expect);
		}
		foreach my $control (sort keys %{ $extra{$name} }) {
			read_case("$name $control?", { mode => 'control', preset => $name, control => $control },
				qr/\Q$name\E \Q$control\E: \Q$extra{$name}->{$control}\E/);
		}
		read_case("$name all knobs?", { mode => 'controls', preset => $name }, qr/\Q$name\E knobs:/);
	}

	# edges (14)
	read_case('Ambiguous sound name?', { mode => 'preset', preset => 'Testing' }, qr/Several Synth sounds match:/);
	read_case('Unknown sound?', { mode => 'preset', preset => 'Zzz Nope' }, qr/No Synth sound called Zzz Nope exists\./);
	read_case('Substring settles?', { mode => 'preset', preset => 'bright test' }, $summary{'Bright Testing'});
	read_case('No sound named?', { mode => 'preset' }, qr/Which Synth sound did you mean\?/);
	read_case('Unknown control?', { mode => 'control', preset => 'Testing Grand', control => 'banana' }, qr/No Synth control called banana/);
	read_case('No control named?', { mode => 'control', preset => 'Testing Grand' }, qr/Which control of Testing Grand/);
	read_case('Unknown family?', { mode => 'family', family => 'Zzz' }, qr/No Synth instrument called Zzz\./);
	read_case('Unknown mode?', { mode => 'teleport' }, qr/could not read that synth question/);
	read_case('Volume is not a synth control.', { mode => 'control', preset => 'Testing Grand', control => 'volume' }, qr/Volume is the sound app/);
	read_case('Studio shapes decline.', { mode => 'studio' }, qr/Studio engine, its pedals, transport and recording are the Studio tools/);
	read_case('The window\'s current sound declines.', { mode => 'current' }, qr/cannot read the sound the open Synth window has chosen/);
	read_case('A plucked sound has no waveform knob?', { mode => 'control', preset => 'Testing Pluck', control => 'waveform' }, qr/Testing Pluck has no waveform/);
	read_case('A piano base has no transpose?', { mode => 'control', preset => 'Testing Grand', control => 'transpose' }, qr/Testing Grand has no transpose/);
	read_case('A base with no drive says so?', { mode => 'control', preset => 'Testing Grand', control => 'drive' }, qr/Testing Grand has no drive/);

	foreach my $vector (@reads) {
		my ($question, $args, $expect) = @{$vector};
		my $r = &subs::guide_synth_answer($args);
		my $refused = ($args->{'mode'} // '') =~ /^(?:teleport|current|studio)$/
			|| (($args->{'mode'} // '') eq 'control' && ($args->{'control'} // '') eq 'volume');
		ok($refused ? ($r && !$r->{'ok'}) : ($r && $r->{'ok'}), "$question (answered or refused cleanly)");
		like($r->{'speech'} // $r->{'error'} // '', $expect, $question);
	}
}
is(scalar @reads, 94, 'the ninety-four fixture synth read statements are all here');

# Spot checks against the real shipped library, outside the fixture.
{
	my $r = &subs::guide_synth_answer({ mode => 'status' });
	ok($r && $r->{'ok'}, 'real library status answers');
	like($r->{'speech'} // '', qr/Synth library: 240 sounds in 12 instruments, Acoustic Piano to Synth Poly; first sound Concert Grand\./, 'real library holds 240 sounds in 12 instruments');
	$r = &subs::guide_synth_answer({ mode => 'counts' });
	ok($r && $r->{'ok'}, 'real library counts answer');
	like($r->{'speech'} // '', qr/12 instruments, 240 sounds: Acoustic Piano 20/, 'real counts name every instrument');
	$r = &subs::guide_synth_answer({ mode => 'control', preset => 'Concert Grand', control => 'filter cutoff' });
	ok($r && $r->{'ok'}, 'real Concert Grand cutoff answers');
	like($r->{'speech'} // '', qr/Concert Grand filter cutoff: 3800/, 'real Concert Grand cutoff is the base value');
	$r = &subs::guide_synth_answer({ mode => 'control', preset => 'Bright Grand', control => 'filter cutoff' });
	ok($r && $r->{'ok'}, 'real Bright Grand cutoff answers');
	like($r->{'speech'} // '', qr/Bright Grand filter cutoff: 5400/, 'real Bright Grand cutoff is its override');
	$r = &subs::guide_synth_answer({ mode => 'control', preset => 'Nylon Pluck', control => 'filter cutoff' });
	ok($r && $r->{'ok'}, 'real Nylon Pluck cutoff answers');
	like($r->{'speech'} // '', qr/Nylon Pluck has no filter cutoff - it is a pluck voice/, 'a plucked sound has no filter cutoff');
	$r = &subs::guide_synth_answer({ mode => 'family', family => 'Bass' });
	ok($r && $r->{'ok'}, 'real Bass family answers');
	like($r->{'speech'} // '', qr/The Bass instrument has 20 sounds: Sub Bass.*Acid Bass/s, 'real Bass sounds list');
	$r = &subs::guide_synth_answer({ mode => 'presets', q => 'grand' });
	ok($r && $r->{'ok'}, 'real grand search answers');
	like($r->{'speech'} // '', qr/matching grand \(\d+\): .*Concert Grand \(Acoustic Piano\)/, 'real grand search matches');
}

# ------------------------------------------------------------ command declines
my @commands;
sub command {
	my ($label) = @_;
	push @commands, $label;
}

{
	foreach my $text (
		'set the synth preset to Bright Testing',
		'select the Testing Grand preset',
		'load the Soft Testing sound',
		'turn the filter cutoff up to 80',
		'set the cutoff to 150',
		'set the attack to 12',
		'turn the volume up',
		'stop the studio transport',
	) {
		my $plan = help::synth_intent_plan($text);
		ok(!$plan, "synth command declines (no staged synth action): $text");
		command("decline $text");
	}
	my $plan = help::music_intent_plan('turn the subtitles on');
	is($plan->{'do'} // '', 'subtitles', 'a neighbouring music command still plans its own action');
	command('turn the subtitles on (music lane)');
}
is(scalar @commands, 9, 'the nine synth command statements are all here');
is(scalar(@reads) + scalar(@commands), 103, 'a hundred and three synth statements in all');

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'synth_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds synth_query');
like($tool->{'desc'} // '', qr/not read here/, 'its words name the window-local boundary');
ok($tool && ($tool->{'args'} // {})->{'control'}, 'it takes a control');
my ($fallback) = grep { ($_->{'name'} // '') eq 'synth_query' } @gb::guide_tools_fallback;
ok($fallback, 'the hand-written fallback row is in step');
is(scalar @gb::guide_tools, 102, 'the registry now holds 102 tools');
is(eval { &subs::voice_verb_group('synth_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/synth_query'}, 'action_37742', 'the synth route names its action');
ok(defined &main::Manager::action_37742, 'the controller action exists');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/synth_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'synth_query'/, 'the browser recognises the verb');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/synth_query => \{ path => '\/manager\/help\/synth_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/guide_program_read_verb.*?synth_query/s, 'programs treat it as a read, no confirmation');

my $controller_pm = read_file('lib/JawnOS/Controller/manager_help.pm');
like($controller_pm, qr/help::guide_intent_plan\(/, 'the controller intent chain is shared');
my $help_pm = help_source();
like($help_pm, qr/help::synth_intent_plan|&synth_intent_plan\(\$question\)/, 'the shared intent chain consults synth_intent_plan');

my $c_app = Mojolicious->new(quiet => 1);
my @keep_tx;
my $controller = sub {
	my ($path) = @_;
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path($path);
	push @keep_tx, $tx;
	return $c_app->build_controller($tx);
};
my $c = $controller->('/manager/help/synth_query');
$c->req->url->query({ mode => 'preset', preset => 'Concert Grand', timestamp => $now });
&main::Manager::action_37742($c);
my $body = $c->res->json;
ok($body && $body->{'ok'}, 'the controller answers');
like($body->{'speech'} // '', qr/Concert Grand \(Acoustic Piano\)/, 'with the named sound');

$c = $controller->('/manager/help/synth_query');
$c->req->url->query({ mode => 'teleport' });
&main::Manager::action_37742($c);
$body = $c->res->json;
ok($body && !$body->{'ok'}, 'an unknown mode is an error, not a guess');

done_testing();
