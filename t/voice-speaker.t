# tests-for: lib/JawnOS/Domain/VoicePrint.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Loader.pm database/schema.sql lib/JawnOS/Domain/Migrations.pm scripts/voice_speaker.pl scripts/build_engine.pl engine/src/bin/jawn_speaker.rs engine/src/speaker.rs engine/src/speaker_math.rs engine/src/lib.rs engine/Cargo.toml
# covers:    Speaker identity: the embedder is a separate process, the profile
#            is a sealed vector per person/microphone, and a match names a
#            person only at or above the threshold. The conversation is keyed
#            by the matched person (not the device), the Guide's prompt gets a
#            hint with the score, and the browser Guide is handed the session's
#            person rather than only the privilege. Reads no live database and
#            needs no model or sherpa libraries.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use JSON::PP qw(encode_json decode_json);
use JawnOSTest;

my $root = root();
my $sandbox = sandbox();

subs::preload($_) for qw(
	db_query db_insert db_delete db_select setting_grabber rightNow
	random_string_creator home secret_seal secret_open
	voice_speaker_bin voice_speaker_model voice_speaker_threshold
	voice_speaker_available voice_speaker_embed voice_print_cosine
	voice_print_probability voice_print_list voice_print_enroll
	voice_print_delete voice_print_match voice_speaker_measure
	voice_speaker_enabled voice_speaker_prompt voice_conversation_for
	cache_get cache_set
);

# ---------------------------------------------------------------- the maths
is(&subs::voice_print_cosine([1, 2, 3], [1, 2, 3]), 1, 'identical vectors score 1');
cmp_ok(&subs::voice_print_cosine([1, 0], [-1, 0]), '<', -0.99, 'opposite vectors score -1');
ok(!defined &subs::voice_print_cosine([1, 0], [0, 1, 2]), 'a different width has no score');
is(&subs::voice_print_probability(0.78), 0.78, 'the score is shown as a fraction');
is(&subs::voice_print_probability(-0.2), 0, 'a negative score clamps to zero');
is(&subs::voice_print_probability(1.4), 1, 'a score above one clamps to one');

# ------------------------------------------- a stand-in embedder, no model
my $model = "$sandbox/fake-speaker.onnx";
write_file($model, "not a real model\n");
my $fake = "$sandbox/fake-speaker";
write_file($fake, <<'FAKE');
#!/bin/sh
# $4 is the WAV after: --model MODEL --file WAV
case "$4" in
  *bob*) printf '%s\n' '{"dim":3,"rate":16000,"seconds":1.0,"embedding":[0,1,0]}' ;;
  *)     printf '%s\n' '{"dim":3,"rate":16000,"seconds":1.0,"embedding":[1,0,0]}' ;;
esac
FAKE
chmod 0755, $fake;
local $ENV{'JAWNOS_SPEAKER_BIN'} = $fake;
local $ENV{'JAWNOS_SPEAKER_MODEL'} = $model;

sub wav_file {
	my ($name) = @_;
	my $path = "$sandbox/$name";
	write_file($path, "RIFF" . ("\0" x 64));
	return $path;
}
my $alice = wav_file('alice-1.wav');
my $alice2 = wav_file('alice-2.wav');
my $bob = wav_file('bob-1.wav');

my $embed = &subs::voice_speaker_embed($alice);
ok($embed->{'ok'}, 'the stand-in embedder returns a vector');
is($embed->{'dim'}, 3, 'the width is carried');

# ------------------------------------------------------------- the profiles
for my $person (
	{ uuid => 'p-alice', name => 'Alice Test', app => 'alice_test', privilege => 'resident' },
	{ uuid => 'p-bob',   name => 'Bob Test',   app => 'bob_test',   privilege => 'resident' },
) {
	&subs::db_insert('people', {
		%{$person}, status => 'active', created => &subs::rightNow(), ost => &subs::rightNow(),
	});
}

my $enrolled = &subs::voice_print_enroll({
	person_uuid => 'p-alice', embedding => [1, 0, 0], model => 'fake', mic => 'test-mic',
});
ok($enrolled->{'ok'}, 'a profile is enrolled');
is($enrolled->{'name'}, 'Alice Test', 'the person is named from the people row');

my $list = &subs::voice_print_list();
is(scalar @{$list}, 1, 'one profile is listed');
is($list->[0]{'name'}, 'Alice Test', 'the list joins the person name');
ok(!exists $list->[0]{'embedding'}, 'the list never returns the vector');

my $match = &subs::voice_speaker_measure($alice2);
ok($match->{'ok'}, 'a measurement runs');
is($match->{'speaker'}, 'Alice Test', 'the enrolled person is named');
is($match->{'percent'}, 100, 'an identical vector is 100%');
is($match->{'profiles'}, 1, 'the number of profiles is reported');

my $stranger = &subs::voice_speaker_measure($bob);
ok($stranger->{'ok'}, 'a stranger is measured');
ok(!defined $stranger->{'speaker'}, 'a stranger below the threshold is not named');
is($stranger->{'nearest'}, 'Alice Test', 'the nearest profile is still reported');
cmp_ok($stranger->{'percent'}, '<', 1, 'and the score is low');

&subs::voice_print_enroll({ person_uuid => 'p-bob', embedding => [0, 1, 0], model => 'fake' });
$match = &subs::voice_speaker_measure($bob);
is($match->{'speaker'}, 'Bob Test', 'the second person is matched to their own profile');

# --------------------------------------------------------- the prompt line
my $prompt = &subs::voice_speaker_prompt({ speaker => { speaker => 'Alice Test', percent => 78 } });
like($prompt, qr/Alice Test/, 'the Guide is told the name');
like($prompt, qr/78%/, 'and the score');
like($prompt, qr/not proof|hint/i, 'and that it is a hint, not proof');
is(&subs::voice_speaker_prompt({ speaker => { speaker => undef, percent => 42 } }), '',
	'a below-threshold match writes no prompt line');

# ------------------------------------------------------- the conversation key
my $chip_conversation = &subs::voice_conversation_for({ chip_id => 'chip-1' }, { force_new => 1 });
my $person_conversation = &subs::voice_conversation_for({
	chip_id => 'chip-1', speaker => { person_uuid => 'p-alice' },
}, { force_new => 1 });
isnt($chip_conversation, $person_conversation,
	'a matched person starts a different thread from the bare device');
is(
	&subs::voice_conversation_for({ chip_id => 'chip-1', speaker => { person_uuid => 'p-alice' } }),
	$person_conversation,
	'the same person keeps one thread across a device',
);

# ------------------------------------------------------------- the switches
ok(&subs::voice_speaker_enabled(), 'an enrolled person with a staged embedder enables the look');
&subs::voice_print_delete({ person_uuid => 'p-alice' });
&subs::voice_print_delete({ person_uuid => 'p-bob' });
is(scalar @{ &subs::voice_print_list() }, 0, 'deleting a person removes their profiles');

# ------------------------------------------------------------ the wiring
my $ai = read_file("$root/lib/JawnOS/Domain/Ai.pm");
like($ai, qr/&subs::voice_speaker_enabled\(\)/, 'a voice turn asks whether to look');
like($ai, qr/\$meta->\{'speaker'\} = \$match/, 'a match rides on the turn meta');
like($ai, qr/\$system \.= &subs::voice_speaker_prompt\(\$meta\)/,
	'the Guide prompt gets the speaker hint');
my $help = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
like($help, qr/person\s*=>\s*\$person_row/, 'the browser Guide passes the session person');
like($help, qr/You are speaking with ' \. \$person_row->\{'name'\}/,
	'and names them in the prompt');

done_testing();
