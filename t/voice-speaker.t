# tests-for: lib/JawnOS/Domain/VoicePrint.pm lib/JawnOS/Domain/People.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Loader.pm database/schema.sql lib/JawnOS/Domain/Migrations.pm scripts/voice_speaker.pl scripts/build_engine.pl engine/src/bin/jawn_speaker.rs engine/src/speaker.rs engine/crates/jawn-audio-core/src/speaker_math.rs engine/src/lib.rs engine/Cargo.toml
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
	voice_speaker_bin voice_speaker_model voice_speaker_seg_model voice_speaker_threshold
	voice_speaker_available voice_speaker_diarize_available voice_speaker_embed
	voice_speaker_diarize voice_print_cosine
	voice_print_probability voice_print_list voice_print_enroll
	voice_print_delete voice_print_match voice_speaker_measure
	voice_print_gate_from_clusters voice_print_gate
	voice_print_only_me_on voice_print_owner_gate voice_print_reinforce
	voice_speaker_enabled voice_speaker_prompt voice_conversation_for
	session_person_name cache_get cache_set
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
diarize=0
wav=""
while [ $# -gt 0 ]; do
  case "$1" in
    --diarize) diarize=1 ;;
    -f|--file) shift; wav="$1" ;;
  esac
  shift
done
if [ "$diarize" = "1" ]; then
  case "$wav" in
    *two-speaker*)
      printf '%s\n' '{"rate":16000,"seconds":5.0,"num_speakers":2,"segments":[{"start":0.0,"end":2.0,"speaker":0,"confidence":0.9},{"start":2.0,"end":5.0,"speaker":1,"confidence":0.9}],"speakers":[{"speaker":0,"seconds":2.0,"segments":1,"confidence":0.9,"embedded":true,"embedding":[1,0,0]},{"speaker":1,"seconds":3.0,"segments":1,"confidence":0.9,"embedded":true,"embedding":[0,1,0]}]}' ;;
    *one-speaker*)
      printf '%s\n' '{"rate":16000,"seconds":4.0,"num_speakers":1,"segments":[{"start":0.0,"end":4.0,"speaker":0,"confidence":0.9}],"speakers":[{"speaker":0,"seconds":4.0,"segments":1,"confidence":0.9,"embedded":true,"embedding":[1,0,0]}]}' ;;
    *short*)
      printf '%s\n' '{"rate":16000,"seconds":1.0,"num_speakers":1,"segments":[{"start":0.0,"end":1.0,"speaker":0,"confidence":0.9}],"speakers":[{"speaker":0,"seconds":1.0,"segments":1,"confidence":0.9,"embedded":true,"embedding":[1,0,0]}]}' ;;
    *)
      printf '%s\n' '{"rate":16000,"seconds":4.0,"num_speakers":2,"segments":[],"speakers":[{"speaker":0,"seconds":2.0,"segments":1,"confidence":0.9,"embedded":true,"embedding":[1,0,0]},{"speaker":1,"seconds":2.0,"segments":1,"confidence":0.9,"embedded":true,"embedding":[0.9,0.1,0]}]}' ;;
  esac
else
  case "$wav" in
    *bob*) printf '%s\n' '{"dim":3,"rate":16000,"seconds":1.0,"embedding":[0,1,0]}' ;;
    *)     printf '%s\n' '{"dim":3,"rate":16000,"seconds":1.0,"embedding":[1,0,0]}' ;;
  esac
fi
FAKE
chmod 0755, $fake;
my $seg_model = "$sandbox/fake-seg.onnx";
write_file($seg_model, "not a real segmentation model\n");
local $ENV{'JAWNOS_SPEAKER_BIN'} = $fake;
local $ENV{'JAWNOS_SPEAKER_MODEL'} = $model;
local $ENV{'JAWNOS_SPEAKER_SEG_MODEL'} = $seg_model;

sub wav_file {
	my ($name) = @_;
	my $path = "$sandbox/$name";
	write_file($path, "RIFF" . ("\0" x 64));
	return $path;
}
my $alice = wav_file('alice-1.wav');
my $alice2 = wav_file('alice-2.wav');
my $bob = wav_file('bob-1.wav');
my $two_speakers = wav_file('two-speaker-clip.wav');
my $one_speaker = wav_file('one-speaker-clip.wav');
my $short_clip = wav_file('short-clip.wav');

my $embed = &subs::voice_speaker_embed($alice);
ok($embed->{'ok'}, 'the stand-in embedder returns a vector');
is($embed->{'dim'}, 3, 'the width is carried');

# ------------------------------------------------------------- the profiles
for my $person (
	{ uuid => 'p-alice', name => 'Alice Test', app => 'alice_test', privilege => 'resident' },
	{ uuid => 'p-bob',   name => 'Bob Test',   app => 'bob_test',   privilege => 'resident' },
	{ uuid => 'p-carol', name => 'Carol Test', app => 'carol_test', privilege => 'resident' },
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

# --------------------------------------------------- diarization and the gate
ok(&subs::voice_speaker_diarize_available(), 'a staged diarizer is available');
my $diar = &subs::voice_speaker_diarize($two_speakers);
ok($diar->{'ok'}, 'a multi-speaker clip is diarized');
is($diar->{'num_speakers'}, 2, 'two local speakers are reported');
is(scalar @{ $diar->{'speakers'} }, 2, 'one cluster embedding per speaker');
is(&subs::voice_speaker_diarize($one_speaker)->{'num_speakers'}, 1,
	'a one-speaker clip has one cluster');

my $gate = &subs::voice_print_gate_from_clusters($diar->{'speakers'}, { person_uuid => 'p-alice' });
is($gate->{'gate'}, 1, 'the owner cluster opens the gate');
is($gate->{'reason'}, 'ok', 'and the reason is ok');
is($gate->{'speaker'}, 'Alice Test', 'the matched person is named');
is($gate->{'cluster'}, 0, 'the owner cluster is named');
cmp_ok($gate->{'similarity'}, '>', 0.99, 'the cluster similarity is reported');

$gate = &subs::voice_print_gate_from_clusters($diar->{'speakers'}, { person_uuid => 'p-bob' });
is($gate->{'gate'}, 1, 'the second person opens the gate on their own cluster');
is($gate->{'speaker'}, 'Bob Test', 'the second person is named');
is($gate->{'cluster'}, 1, 'the right cluster is named');

$gate = &subs::voice_print_gate_from_clusters($diar->{'speakers'}, { person_uuid => 'p-nobody' });
is($gate->{'gate'}, 0, 'a person with no profile does not open the gate');
is($gate->{'reason'}, 'no_owner_profile', 'and says why');

$gate = &subs::voice_print_gate_from_clusters(
	[ { speaker => 0, seconds => 4.0, embedding => [0, 1, 0] } ],
	{ person_uuid => 'p-alice' });
is($gate->{'gate'}, 0, 'another voice does not open the owner gate');
is($gate->{'reason'}, 'below_threshold', 'a stranger is below the threshold');

$gate = &subs::voice_print_gate_from_clusters(
	[ { speaker => 0, seconds => 1.0, embedding => [1, 0, 0] } ],
	{ person_uuid => 'p-alice' });
is($gate->{'gate'}, 0, 'a short cluster does not open the gate');
is($gate->{'reason'}, 'too_short', 'the duration rule refuses it');

$gate = &subs::voice_print_gate_from_clusters(
	[ { speaker => 0, seconds => 2.0, embedding => [1, 0, 0] } ],
	{ person_uuid => 'p-alice', profiles => [
		{ uuid => 'a', person_uuid => 'p-alice', name => 'Alice Test', embedding => [1, 0, 0] },
		{ uuid => 'b', person_uuid => 'p-bob', name => 'Bob Test', embedding => [1, 0, 0] },
	] });
is($gate->{'gate'}, 0, 'two people with the same profile do not open the gate');
is($gate->{'reason'}, 'ambiguous_identity', 'the identity margin refuses it');

$gate = &subs::voice_print_gate_from_clusters(
	[ { speaker => 0, seconds => 2.0, embedding => [1, 0, 0] },
	  { speaker => 1, seconds => 2.0, embedding => [1, 0.05, 0] } ],
	{ person_uuid => 'p-alice', profiles => [
		{ uuid => 'a', person_uuid => 'p-alice', name => 'Alice Test', embedding => [1, 0, 0] },
	] });
is($gate->{'gate'}, 0, 'two clusters that both look like the owner refuse the gate');
is($gate->{'reason'}, 'ambiguous_cluster', 'the cluster margin refuses it');

my $gate_run = &subs::voice_print_gate($two_speakers, { person_uuid => 'p-alice' });
is($gate_run->{'gate'}, 1, 'the whole diarize-then-match path opens for the owner');
is($gate_run->{'diarized'}{'num_speakers'}, 2, 'the diarized shape rides along');
$gate_run = &subs::voice_print_gate($short_clip, { person_uuid => 'p-alice' });
is($gate_run->{'gate'}, 0, 'a short clip refuses the whole path');
is($gate_run->{'reason'}, 'too_short', 'and names the duration rule');

# ------------------------------------------------- the only-me owner gate
my $owner_off = &subs::voice_print_owner_gate($two_speakers, { only_me => 0 });
is($owner_off->{'allowed'}, 1, 'with the switch off the owner gate allows everything');
my $owner_on = &subs::voice_print_owner_gate($two_speakers, { only_me => 1, person_uuid => 'p-alice' });
is($owner_on->{'allowed'}, 1, 'with the switch on the owner cluster is allowed');
is($owner_on->{'gate'}, 1, 'the gate bit is set');
is($owner_on->{'name'}, 'Alice Test', 'and the owner is named');
my $owner_no = &subs::voice_print_owner_gate($short_clip, { only_me => 1, person_uuid => 'p-alice' });
is($owner_no->{'allowed'}, 0, 'a short or unclear clip is refused');
is($owner_no->{'reason'}, 'too_short', 'and says why');

# --------------------------------------------------- bounded reinforcement
is(&subs::session_person_name('p-alice'), 'Alice Test', 'the session person name helper names a person');
my $reinforced = &subs::voice_print_reinforce({
	person_uuid => 'p-alice', embedding => [1, 0, 0], mic => 'reinforce-mic', model => 'fake',
});
ok($reinforced->{'ok'}, 'a clear matching sample is kept as reinforcement');
is($reinforced->{'reinforced'}, 1, 'the reply marks it as reinforcement');
is($reinforced->{'samples'}, 1, 'the per-microphone sample count is reported');
my @reinforced_rows = grep { ($_->{'source'} // '') eq 'reinforce' } @{ &subs::voice_print_list() };
is(scalar @reinforced_rows, 1, 'the new row records the reinforce source');
my $too_far = &subs::voice_print_reinforce({
	person_uuid => 'p-alice', embedding => [0, 1, 0], mic => 'reinforce-mic', model => 'fake',
});
ok(!$too_far->{'ok'}, 'a clip that does not match the enrolled voice is refused');
is($too_far->{'reason'}, 'below_threshold', 'with the threshold reason');
my $not_enrolled = &subs::voice_print_reinforce({
	person_uuid => 'p-carol', embedding => [1, 0, 0], mic => 'reinforce-mic', model => 'fake',
});
ok(!$not_enrolled->{'ok'}, 'a person with no profile cannot be reinforced');
is($not_enrolled->{'reason'}, 'not_enrolled', 'and is told to enrol first');
my $ambiguous = &subs::voice_print_reinforce({
	person_uuid => 'p-alice', embedding => [1, 0, 0], mic => 'amb-mic', model => 'fake',
	profiles => [
		{ uuid => 'a', person_uuid => 'p-alice', name => 'Alice Test', embedding => [1, 0, 0], mic => 'amb-mic' },
		{ uuid => 'b', person_uuid => 'p-bob', name => 'Bob Test', embedding => [1, 0, 0], mic => 'amb-mic' },
	],
});
ok(!$ambiguous->{'ok'}, 'a sample too close to another enrolled person is refused');
is($ambiguous->{'reason'}, 'ambiguous_identity', 'with the identity margin reason');
my @cap_results;
for my $n (1 .. 6) {
	push @cap_results, &subs::voice_print_reinforce({
		person_uuid => 'p-alice', embedding => [1, 0, 0], mic => 'cap-mic', model => 'fake',
	});
}
is(scalar(grep { $_->{'ok'} } @cap_results), 5, 'five samples fit under the per-microphone cap');
ok(!$cap_results[5]{'ok'}, 'the sixth sample is refused');
is($cap_results[5]{'reason'}, 'full', 'and the cap reason is reported');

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
like($ai, qr/voice_print_owner_gate/, 'a watch/deck command asks the owner gate');
like($help, qr/gate_only/, 'the listen route answers the desktop gate check');
like($help, qr/voice_print_owner_gate/, 'and gates the final Guide clip');

done_testing();
