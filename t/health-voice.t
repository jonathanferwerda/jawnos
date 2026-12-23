# tests-for: lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Controller/manager_display_app.pm lib/JawnOS/Routes/manager_intelligence.pm lib/JawnOS/Domain/VoicePrint.pm lib/JawnOS/Domain/Loader.pm templates/apps/display.html.ep public/js/manager/persona_voice.js public/js/manager/display/06_accessibility.js public/js/manager/help/02_converse_coding_wiring.js lib/JawnOS/Manager/Core1_tables_hooks.pm perl/help/topics_apps.pl
# covers:    The Intelligence app enrols a voice from the Guide pill: the clip is
#            converted to one 16 kHz mono WAV and embedded in the off-request
#            child, the parent writes one sealed profile for the chosen person
#            and microphone, Forget removes it, and the switch stops the naming
#            without deleting the profile. A bare machine says which half is
#            missing instead of offering the button. Reads a sandbox database and
#            a stand-in embedder; no model, no sherpa libraries, no live house.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp ();
use JawnOSTest;

my $root = root();
my $sandbox = sandbox();

require "$root/lib/JawnOS/Domain/Loader.pm" unless defined &subs::preload;
subs::preload($_) for qw(
	db_query db_insert db_delete db_select setting_grabber setting_setter rightNow
	random_string_creator home secret_seal secret_open
	voice_speaker_bin voice_speaker_model voice_speaker_available
	voice_speaker_look_on voice_clip_wav_file voice_speaker_embed
	voice_print_list voice_print_enroll voice_print_delete voice_print_match
	voice_print_reinforce voice_speaker_enabled
);
require "$root/lib/JawnOS/Controller/manager_health_app.pm";
require "$root/lib/JawnOS/Controller/manager_intelligence.pm";

# ---------------------------------------------------------------- the source
my $routes = read_file("$root/lib/JawnOS/Routes/manager_intelligence.pm");
like($routes, qr{\[92406,\s*'post',\s*'/manager/intelligence/voice',\s*'action_92406'\]},
	'the voice profile has its own write route');

my $ctl = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($ctl, qr/^sub action_92406\b/m, 'the voice action is defined');
like($ctl, qr/Only the owner may change a voice profile/, 'and it checks the principal');
like($ctl, qr/source\s*=>\s*'intelligence'/, 'the profile records that the window wrote it');
like($ctl, qr/if \(\$op eq 'look'\)/, 'the switch has its own op');
like($ctl, qr/if \(\$op eq 'forget'\)/, 'and forgetting has one');
like($ctl, qr/voice_print_reinforce/, 'reinforcement is bounded in the domain');
like($ctl, qr/\$op eq 'reinforce'/, 'and has its own op');
like($ctl, qr/voice_ready\s*=>\s*\$voice_state->\{'ready'\}/, 'the window renders whether the recorder is here');

my $tpl = read_file("$root/templates/apps/display.html.ep");
like($tpl, qr/id="health_voice_record"/, 'the Accessibility card draws the enrol button');
like($tpl, qr/id="health_voice_reinforce"/, 'and the reinforce button');
like($tpl, qr/Reinforce voice/, 'which says what it does');
like($tpl, qr/id="health_voice_stop"/, 'and the stop button');
like($tpl, qr/id="health_voice_person"/, 'the person picker');
like($tpl, qr/id="health_voice_mic"/, 'the microphone label');
like($tpl, qr/id="health_voice_look"/, 'the naming switch');
like($tpl, qr/id="health_voice_profiles"/, 'and the profile list');
like($tpl, qr/Record and enrol/, 'the button says what it will do');
like($tpl, qr/Let the Guide tell who is speaking from the voice/, 'the switch says what it will do');
like($tpl, qr/never unlocks anything/, 'the note says a profile is not a password');

my $js = read_file("$root/public/js/manager/persona_voice.js");
like($js, qr{/manager/intelligence/voice}, 'the script posts to the voice route');
like($js, qr/jawnClipListen/, 'it records with the shared clip recorder');
like($js, qr/onBlob/, 'and takes the clip instead of a transcript');
like($js, qr/op: 'forget'/, 'Forget posts the forget op');
like($js, qr/op: 'look'/, 'the switch posts the look op');
like($js, qr/#health_voice_reinforce/, 'the reinforce button is wired');
like($js, qr/personaVoiceOp/, 'the recorder carries the chosen op');
my $recorder = read_file("$root/public/js/manager/help/02_converse_coding_wiring.js");
like($recorder, qr/opts\.onBlob\(blob\)/, 'the shared recorder hands a caller the clip when asked');

my $core = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
like($core, qr{/js/manager/persona_voice\.js}, 'the script is a bundle entry');
like($core, qr{display\s*=>\s*\[qw\([^)]*persona_voice\.js}, 'and Display loads it in its chunk');
my $display_ctl = read_file("$root/lib/JawnOS/Controller/manager_display_app.pm");
like($display_ctl, qr/voice_ready\s*=>\s*\$voice_state->\{'ready'\}/, 'the Display page passes the voice recorder state');
like($display_ctl, qr/voice_profiles\s*=>\s*\$voice_state->\{'profiles'\}/, 'and the voice profiles');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/persona_voice\.js/, 'the help topic names the new script');
like($help, qr/Recognise your voice/, 'and explains the voice profile');
like($help, qr/never unlocks anything/, 'including that it is not a password');

# ------------------------------------------------------- a stand-in embedder
my $model = "$sandbox/fake-speaker.onnx";
write_file($model, "not a real model\n");
my $fake = "$sandbox/fake-speaker";
write_file($fake, <<'FAKE');
#!/bin/sh
# the Perl side only reads the JSON; a stand-in vector is enough to prove the pipe
printf '%s\n' '{"dim":3,"rate":16000,"seconds":1.0,"embedding":[1,0,0]}'
FAKE
chmod 0755, $fake;
local $ENV{'JAWNOS_SPEAKER_BIN'} = $fake;
local $ENV{'JAWNOS_SPEAKER_MODEL'} = $model;

for my $person (
	{ uuid => 'p-alice', name => 'Alice Test', app => 'alice_test', privilege => 'resident' },
	{ uuid => 'p-bob',   name => 'Bob Test',   app => 'bob_test',   privilege => 'resident' },
) {
	&subs::db_insert('people', {
		%{$person}, status => 'active', created => &subs::rightNow(), ost => &subs::rightNow(),
	});
}

# ------------------------------------------------------------- the switch
{
	local *subs::setting_grabber = sub { return 'off' };
	ok(!&subs::voice_speaker_look_on(), 'speaker_id off turns the naming off');
}
{
	local *subs::setting_grabber = sub { return '' };
	ok(&subs::voice_speaker_look_on(), 'a house that never wrote it keeps the naming on');
}

# ------------------------------------------------- the clip becomes one WAV
# The browser hands back webm/opus or mp4/aac; the embedder reads a 16-bit PCM
# WAV. The conversion is real ffmpeg, so it is skipped where ffmpeg is absent.
sub tiny_wav {
	my ($rate, $channels, $seconds) = @_;
	my $frames = int($rate * $seconds);
	my $bits = 16;
	my $data = "\\0\\0" x ($frames * $channels);
	my $block = $channels * $bits / 8;
	my $fmt = pack('vvVVvv', 1, $channels, $rate, $rate * $block, $block, $bits);
	return 'RIFF' . pack('V', 4 + 8 + length($fmt) + 8 + length($data)) . 'WAVE'
		. 'fmt ' . pack('V', length($fmt)) . $fmt
		. 'data' . pack('V', length($data)) . $data;
}
my $have_ffmpeg = scalar grep { -x "$_/ffmpeg" } split /:/, ($ENV{'PATH'} // '');
SKIP: {
	skip 'ffmpeg is not installed', 4 unless $have_ffmpeg;
	my $converted = &subs::voice_clip_wav_file(tiny_wav(8000, 2, 0.4));
	ok($converted->{'ok'}, 'a recorder clip converts to a WAV');
	my $bytes = read_file($converted->{'path'}, binmode => ':raw');
	is(substr($bytes, 0, 4), 'RIFF', 'the result is a RIFF file');
	is(unpack('v', substr($bytes, 22, 2)), 1, 'mono');
	is(unpack('V', substr($bytes, 24, 4)), 16000, 'at 16 kHz');
	unlink $converted->{'path'};
}
ok(!&subs::voice_clip_wav_file('')->{'ok'}, 'an empty clip is refused');

# ------------------------------------------------------------- the route
package HealthVoiceController;
sub new {
	my ($class, %params) = @_;
	my $body = delete $params{'_body'};
	return bless { params => { %params }, body => (defined $body ? $body : ''), json => undef }, $class;
}
sub param { return $_[0]->{'params'}{ $_[1] } }
sub req { return bless { body => $_[0]->{'body'} }, 'HealthVoiceRequest' }
sub render {
	my ($self, %arg) = @_;
	$self->{'json'} = $arg{'json'} if exists $arg{'json'};
	return $self;
}
sub rendered_json { return $_[0]->{'json'} }
package HealthVoiceRequest;
sub body { return $_[0]->{'body'} }
package main;

my (@clips, @settings);
sub run_voice {
	my (%params) = @_;
	my $c = HealthVoiceController->new(%params);
	Manager::action_92406($c);
	return $c->rendered_json();
}

{
	local *subs::voice_funnel_self_app = sub { return 'alice_test' };
	# The real helper forks to Mojo's subprocess pool; this test needs the answer.
	local *subs::render_in_subprocess = sub {
		my ($c, $work, $render) = @_;
		my $r = eval { $work->() };
		$r = { ok => 0, error => "$@" } unless ref $r eq 'HASH';
		$render->($c, $r);
	};
	local *subs::voice_clip_wav_file = sub {
		my ($bytes) = @_;
		push @clips, length $bytes;
		my ($fh, $path) = File::Temp::tempfile('health-voice-XXXXXX', TMPDIR => 1, SUFFIX => '.wav', UNLINK => 0);
		binmode $fh;
		print {$fh} $bytes;
		close $fh;
		return { ok => 1, path => $path };
	};
	local *subs::setting_setter = sub {
		my ($opts) = @_;
		push @settings, { %{$opts} };
		return 1;
	};

	my $enrolled = run_voice(op => 'enroll', person => 'alice_test', mic => 'desk', _body => 'a webm clip');
	ok($enrolled->{'ok'}, 'the window enrols a voice');
	is(scalar @clips, 1, 'the clip is converted once, in the child');
	is($enrolled->{'name'}, 'Alice Test', 'the reply names the person');
	is(scalar @{ $enrolled->{'profiles'} || [] }, 1, 'and carries the profile list');
	my $profile = ($enrolled->{'profiles'} || [])->[0] || {};
	is($profile->{'mic'}, 'desk', 'the microphone label is kept');
	is($profile->{'source'}, 'intelligence', 'the row says the window wrote it');
	ok(&subs::voice_speaker_enabled(), 'with a profile and a staged embedder the naming is on');
	{
		local *subs::setting_grabber = sub {
			my ($opts) = @_;
			return (($opts->{'setting'} // '') eq 'speaker_id') ? 'off' : '';
		};
		ok(!&subs::voice_speaker_enabled(), 'and the switch off stops it without deleting the profile');
	}

	my $look = run_voice(op => 'look', value => 'off');
	ok($look->{'ok'}, 'the switch saves');
	is($look->{'look'}, 0, 'and the reply says it is off');
	is_deeply([ map { [ $_->{'app'}, $_->{'setting'}, $_->{'value'} ] } @settings ],
		[ [ 'voice', 'speaker_id', 'off' ] ], 'the row the reader asks for is the row written');

	my $refused = run_voice(op => 'forget', uuid => '..%2fetc');
	ok(!$refused->{'ok'}, 'a shape that is not a uuid is refused');

	my $forgotten = run_voice(op => 'forget', uuid => $profile->{'uuid'});
	ok($forgotten->{'ok'}, 'Forget removes the profile');
	is(scalar @{ $forgotten->{'profiles'} || [] }, 0, 'and the list comes back empty');

	my $silent = run_voice(op => 'enroll', person => 'alice_test');
	ok(!$silent->{'ok'}, 'a clip with no audio is refused');
	is($silent->{'error'}, 'no-audio', 'with the reason the window knows');
	is(scalar @clips, 1, 'and nothing is measured');

	my $nobody = run_voice(op => 'enroll', person => 'nobody_here', _body => 'clip');
	ok(!$nobody->{'ok'}, 'an unknown person is refused');
	is($nobody->{'error'}, 'no such person', 'and named as such');

	my $again = run_voice(op => 'enroll', person => 'alice_test', mic => 'desk', _body => 'clip');
	ok($again->{'ok'}, 'a fresh enrolment stores one profile');
	my $reinforced = run_voice(op => 'reinforce', person => 'alice_test', mic => 'desk', _body => 'clip');
	ok($reinforced->{'ok'}, 'the route reinforces an existing voice');
	is($reinforced->{'reinforced'}, 1, 'the reply marks it as a reinforcement');
	is(scalar @{ $reinforced->{'profiles'} || [] }, 2, 'and the profile list grows');

	my $bad = run_voice(op => 'steal', person => 'alice_test');
	ok(!$bad->{'ok'}, 'an unknown op is refused');
	{
		local $ENV{'JAWNOS_SPEAKER_BIN'} = "$sandbox/no-such-embedder";
		my $bare = run_voice(op => 'enroll', person => 'alice_test', _body => 'clip');
		ok(!$bare->{'ok'}, 'a machine without the recorder refuses');
		ok($bare->{'missing'}, 'and says the embedder is what is missing');
		like($bare->{'error'}, qr/recorder/, 'in words the pill can show');
	}
	{
		local *subs::person_for_device = sub { return { app => 'bob_test' } };
		my $locked = run_voice(op => 'enroll', person => 'alice_test', _body => 'clip');
		ok(!$locked->{'ok'}, 'another person cannot write a profile');
		like($locked->{'error'}, qr/Only the owner/, 'the principal is the door');
	}
}

done_testing();
