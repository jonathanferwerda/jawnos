# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_misc11.pm lib/JawnOS/Controller/manager_sound.pm lib/JawnOS/Controller/manager_help.pm templates/manager.html.ep public/js/chunks/assistant.js public/js/manager/help.js perl/help/topics_devices.pl docs/voice-inputs.md
# covers:    The Guide's response-type speech policy: answers, questions and
#            errors speak by default while action confirmations (music, window
#            and screen changes, app writes) stay silent unless Actions is
#            ticked; the associate's config menu has the Response types
#            checkboxes; the assistant/say route checks the kind and the desktop
#            wake listener gets the kind table with its ask response.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

&subs::preload($_) for qw(guide_response_kind guide_speech_allowed guide_speech_kinds);

my %settings;
{
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $settings{ $q->{'setting'} };
	};

	my $kinds = &subs::guide_speech_kinds();
	is_deeply($kinds,
		{ answer => 1, action => 0, question => 1, error => 1 },
		'answers, questions and errors speak by default; actions stay silent');
	ok(&subs::guide_speech_allowed('answer'), 'an answer is spoken');
	ok(!&subs::guide_speech_allowed('action'), 'an action confirmation is silent');
	ok(&subs::guide_speech_allowed('question'), 'a question is spoken');
	ok(&subs::guide_speech_allowed('error'), 'an error is spoken');

	$settings{'assistant_speech_action'} = 'on';
	ok(&subs::guide_speech_allowed('action'), 'ticking Actions turns action confirmations on');
	$settings{'assistant_speech_answer'} = 'off';
	ok(!&subs::guide_speech_allowed('answer'), 'unticking Answers silences informational replies');
}

is(&subs::guide_response_kind({ handled => 1, action => 'weather' }), 'answer',
	'a weather read is an answer');
is(&subs::guide_response_kind({ handled => 1, action => 'play_music' }), 'action',
	'playing music is an action confirmation');
is(&subs::guide_response_kind({ handled => 1, action => 'close_windows' }), 'action',
	'closing windows is an action confirmation');
is(&subs::guide_response_kind({ handled => 1, action => 'app', app_action => { kind => 'write' } }), 'action',
	'an app write is an action confirmation');
is(&subs::guide_response_kind({ handled => 1, action => 'app', app_action => { kind => 'read' } }), 'answer',
	'an app read is an answer');
is(&subs::guide_response_kind({ handled => 1, action => 'create', staged => 'uuid-1' }), 'question',
	'a staged write asks the person to confirm');
is(&subs::guide_response_kind({ handled => 1, action => 'ask' }), 'question',
	'an ask is a question');
is(&subs::guide_response_kind({ handled => 1, action => 'weather', error => 'no weather' }), 'error',
	'a failed read is an error');
is(&subs::guide_response_kind({ handled => 1, action => 'say' }), 'answer', 'say is an answer');
is(&subs::guide_response_kind({ handled => 1, action => 'done' }), 'action', 'done is an action confirmation');

my $root = root();
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/guide_response_kind guide_speech_allowed guide_speech_kinds/,
	'the speech helpers are in the domain loader map');

my $mgr = read_file("$root/templates/manager.html.ep");
like($mgr, qr/assistant_speech_types/, 'the associate config menu has a Response types dropdown');
like($mgr, qr/Response types/, 'the dropdown is labelled Response types');
for my $kind (qw(answer action question error)) {
	like($mgr, qr/data-speech-kind="\Q$kind\E"/, "it has a $kind checkbox");
}
like($mgr, qr/action\s*=>\s*0/, 'Actions starts unticked (silent)');

my $assistant = read_file("$root/public/js/chunks/assistant.js");
like($assistant, qr/function assistantSpeak\(text, kind\)/, 'the associate speech call carries a response kind');
like($assistant, qr/kind: kind/, 'the kind is posted with the reply');
like($assistant, qr/function assistantSpeechKindForAction\(/, 'actions are classified into response kinds');
like($assistant, qr/assistantSpeak\(friendly, assistantSpeechKindForAction\(a, result\)\)/,
	'an action confirmation is spoken with its kind');
like($assistant, qr/function assistantSpeechTypeChange\(/, 'the response-type checkboxes have a change handler');
like($assistant, qr/assistant_speech_' \+ kind/, 'and write the per-kind setting');

my $helpjs = read_file("$root/public/js/manager/help.js");
like($helpjs, qr/action_kind: r\.kind \|\| ''/, 'the server result carries whether an app action was a read');

my $say = read_file("$root/lib/JawnOS/Controller/manager_misc11.pm");
like($say, qr/param\('kind'\)/, 'the say route reads the response kind');
like($say, qr/guide_speech_allowed\(\$kind\)/, 'and checks the response-type switch before speaking');

my $sound = read_file("$root/lib/JawnOS/Controller/manager_sound.pm");
like($sound, qr/guide_response_kind\(\$brain\)/, 'the wake ask route classifies the reply');
like($sound, qr/kinds => &subs::guide_speech_kinds\(\)/, 'and returns the live response-type table');

my $ai = read_file("$root/lib/JawnOS/Domain/Ai.pm");
like($ai, qr/my \$reply_kind = 'answer'/, 'the local say_it path tracks the response kind');
like($ai, qr/return unless &subs::guide_speech_allowed\(\$kind\)/, 'and honours the speech types');

my $topic = read_file("$root/perl/help/topics_devices.pl");
like($topic, qr/Response types dropdown/, 'the associate help topic names Response types');
like($topic, qr/Answers and information/, 'and names the answer type');
like($topic, qr/off by default/, 'and says Actions starts silent');

my $doc = read_file("$root/docs/voice-inputs.md");
like($doc, qr/fresh \*\*Hey Jawn\*\*/, 'the voice doc describes the barge-in wake word');
like($doc, qr/Response types dropdown/, 'and the shared response types');

done_testing();
