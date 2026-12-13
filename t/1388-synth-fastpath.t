# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideSynth.pm
# covers:    the fast path for synth questions: spoken and typed
#           questions about the Synth preset library (how many sounds,
#           the instruments, one family's sounds, sounds matching
#           words, one named sound, one named sound's named control
#           or all its knobs) settle without the model in the watch
#           funnel, the Guide's deterministic rule and its learned
#           fast path, while the parser declines music playback (the
#           music lanes), Studio transport, pedals and recording
#           (the Studio lanes), volume (the sound app), the sound
#           chosen in the open Synth window and its arpeggiator
#           (window-local state with no server source), and every
#           command (no staged synth action exists).

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use JawnOSTest;

# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-synthfp-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table appointments (uuid text, app text, model text, type text, timestamp text, duration text, total text, quantity text, amount text, unit text, measures text, server_time text, source text, account text, movement text, data text, item text, vendor text, file text, warranty text)');
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
$db->query('create table people (app text, name text, status text)');
$db->query('create table notes (uuid text, timestamp text, server_time text, app text, device text, text text, ost text, category text, status text)');
$db->query('create table mailbox (uuid text, timestamp text, status text, subject text, body text, seen text, starred text)');
$db->query('create table magazine (uuid text, timestamp text, server_time text, category text, content text, status text, title text, warranty text, teaser text)');
$db->query('create table warehouse (uuid text, timestamp text, server_time text, item text, quantity text, place text)');
$db->query('create table guide_turn (uuid text, timestamp text, server_time text, device text, surface text, topic text, window_app text, question text, answer text, action text, action_args text, action_ok text, action_app text, verdict text, outcome text)');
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

# ------------------------------------------------------------ synth, spoken
my @synth_questions = (
	[ 'How many synth sounds are there?', qr/12 instruments, 240 sounds: Acoustic Piano 20/ ],
	[ 'How many synth presets are there?', qr/240 sounds/ ],
	[ 'What synth instruments are there?', qr/Synth instruments: Acoustic Piano \(20\)/ ],
	[ 'What sounds are in the Bass family?', qr/The Bass instrument has 20 sounds: Sub Bass.*Acid Bass/s ],
	[ 'What presets are in Bass?', qr/The Bass instrument has 20 sounds/ ],
	[ 'Find synth presets matching grand.', qr/matching grand \(\d+\): .*Concert Grand/s ],
	[ 'What is the filter cutoff of Concert Grand?', qr/Concert Grand filter cutoff: 3800 \(knob 75 of 100\)\./ ],
	[ 'What is the attack of Bright Grand?', qr/Bright Grand attack: 0\.004/ ],
	[ 'Tell me about the Nylon Pluck preset.', qr/Nylon Pluck \(Guitar & Plucked\): pluck voice/ ],
	[ 'What does Acid Bass sound like?', qr/Acid Bass \(Bass\): subtractive voice/ ],
	[ 'Show me the synth knobs of Concert Grand.', qr/Concert Grand knobs: filter cutoff 3800/ ],
	[ 'List the synth presets.', qr/Synth sounds \(240\): Concert Grand \(Acoustic Piano\)/ ],
	[ 'What is in the synth library?', qr/Synth library: 240 sounds in 12 instruments/ ],
	[ 'What is the resonance of Acid Bass?', qr/Acid Bass resonance: 12/ ],
);
foreach my $case (@synth_questions) {
	my ($text, $expect) = @{$case};
	my $r = eval { &subs::voice_funnel_synth_answer($text, { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'synth', "synth fast path handles: $text");
	like($r->{'speech'} // '', $expect, "synth fast path answers: $text");
}
foreach my $text (
	'Play the testing song now.',
	'Pause the music.',
	"What's playing right now?",
	'Play the next episode.',
	'Stop the studio transport.',
	'Start recording in the studio.',
	'Turn up the studio pedal.',
	'Turn the volume up.',
	'What volume am I at?',
	'Set the synth preset to Bright Grand.',
	'Turn the filter cutoff up to 80.',
	'What preset is currently loaded?',
	'Which preset am I on?',
	'Is the arpeggiator on?',
	'How many unread emails do I have?',
	'What are the latest headlines?',
) {
	my $r = eval { &subs::voice_funnel_synth_answer($text, { chip_id => $device }) };
	ok(!$r || !$r->{'handled'}, "synth fast path declines: $text");
}

# ------------------------------------------------------------ through the whole funnel
{
	my $r = eval { &subs::voice_funnel_fast('How many synth sounds are there?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'synth', 'the chain hands the count question to synth');
}
{
	my $r = eval { &subs::voice_funnel_fast('What is the filter cutoff of Concert Grand?', { chip_id => $device }) };
	ok($r && $r->{'handled'} && ($r->{'kind'} // '') eq 'synth', 'the chain hands the control question to synth');
}
{
	my $r = eval { &subs::voice_funnel_fast('Play the testing song now.', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'synth', 'the chain leaves a named play to the music lanes');
}
{
	my $r = eval { &subs::voice_funnel_fast('Stop the studio transport.', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'synth', 'the chain leaves studio transport to the Studio lanes');
}
{
	my $r = eval { &subs::voice_funnel_fast('Turn the volume up.', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'synth', 'the chain leaves volume to the sound app');
}
{
	my $r = eval { &subs::voice_funnel_fast('Set the synth preset to Bright Grand.', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') ne 'synth', 'the chain leaves a synth command unclaimed (no staged synth action)');
}
{
	my $r = eval { &subs::voice_funnel_fast('How much money do I have left?', { chip_id => $device }) };
	ok(!$r || ($r->{'kind'} // '') !~ /^(?:inventory|warehouse|budget|accounting|market|email|gallery|news|music|synth)$/, 'a money question is not claimed by synth (or any panel)');
}

# ------------------------------------------------------------ the Guide's rule
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'How many synth sounds are there?' }) };
	is($rule->{'action'} // '', 'synth_query', 'the Guide rule routes the count question');
	is($rule->{'params'}->{'mode'} // '', 'counts', 'as counts');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What is the filter cutoff of Concert Grand?' }) };
	is($rule->{'action'} // '', 'synth_query', 'the Guide rule routes the control question');
	is($rule->{'params'}->{'mode'} // '', 'control', 'as a control read');
	is($rule->{'params'}->{'control'} // '', 'filter cutoff', 'for the filter cutoff');
}
{
	my $rule = eval { &subs::guide_turn_action_rule({ question => 'What sounds are in the Bass family?' }) };
	is($rule->{'action'} // '', 'synth_query', 'the Guide rule routes the family question');
}
foreach my $text (
	'Play the testing song now.',
	'Stop the studio transport.',
	'Turn the volume up.',
	'Set the synth preset to Bright Grand.',
	'What is the balance of my koho account?',
) {
	my $rule = eval { &subs::guide_turn_action_rule({ question => $text }) };
	ok(!$rule || ($rule->{'action'} // '') ne 'synth_query', "the Guide rule leaves it alone: $text");
}

# ------------------------------------------------------------ the learned fast path
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-syn-1', ?, 'act', 'how many synth sounds are there', '12 instruments, 240 sounds.', 'synth_query', '1')", $now);
$db->query("insert into guide_turn (uuid, timestamp, surface, question, answer, action, verdict) values ('turn-syn-2', ?, 'act', 'what is the filter cutoff of concert grand', 'Concert Grand filter cutoff: 3800.', 'synth_query', '1')", $now);
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'How many synth sounds are there?' }) };
	is($fast->{'action'} // '', 'synth_query', 'a labelled synth turn makes the same question fast');
	is($fast->{'params'}->{'mode'} // '', 'counts', 'with the mode the extractor settled');
}
{
	my $fast = eval { &subs::guide_turn_action_fast({ question => 'What is the filter cutoff of Concert Grand?' }) };
	is($fast->{'action'} // '', 'synth_query', 'a labelled control turn makes the same question fast');
	is($fast->{'params'}->{'control'} // '', 'filter cutoff', 'with the control the extractor settled');
}

done_testing();
