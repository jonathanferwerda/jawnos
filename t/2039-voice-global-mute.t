# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Controller/manager_misc11.pm perl/help.pl perl/help/topics_features.pl docs/voice-inputs.md docs/voice-funnel.md
# covers:    The global Guide speech mute, distinct from the one-utterance
#            Mute controls: "Please don't say anything" and "Mute yourself
#            ongoing" set the synced assistant_speech_muted switch and stop the
#            current reply, the speech gate returns silent on every surface,
#            and "Speak your replies again" clears it.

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

&subs::preload($_) for qw(guide_speech_allowed guide_speech_kinds guide_speech_muted guide_speech_mute_set);
require './perl/help.pl';

my ($mute_calls, %settings) = (0);
{
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return $settings{ $q->{'setting'} };
	};
	local *subs::setting_setter = sub {
		my ($q) = @_;
		$settings{ $q->{'setting'} } = $q->{'value'};
		return 1;
	};
	local *subs::say_mute = sub { $mute_calls++; return 1 };

	ok(!&subs::guide_speech_muted(), 'speech is not globally muted by default');
	ok(&subs::guide_speech_allowed('answer'), 'an answer speaks before any mute');
	is_deeply(&subs::guide_speech_kinds(),
		{ answer => 1, action => 0, question => 1, error => 1 },
		'the response-type table is unchanged before the mute');

	is(&subs::guide_speech_mute_set(1), 1, 'turning the global mute on saves it');
	ok(&subs::guide_speech_muted(), 'the global mute is on');
	is($settings{'assistant_speech_muted'}, 'on', 'stored in the synced house setting');
	is($mute_calls, 1, 'turning it on stops the reply speaking now');
	ok(!&subs::guide_speech_allowed('answer'), 'answers are silent while muted');
	ok(!&subs::guide_speech_allowed('question'), 'questions are silent while muted');
	ok(!&subs::guide_speech_allowed('error'), 'errors are silent while muted');
	is_deeply(&subs::guide_speech_kinds(),
		{ answer => 0, action => 0, question => 0, error => 0 },
		'the desktop listener gets an all-silent table');

	is(&subs::guide_speech_mute_set(0), 1, 'turning the global mute off saves it');
	ok(!&subs::guide_speech_muted(), 'the global mute is off');
	is($settings{'assistant_speech_muted'}, 'off', 'stored as off');
	is($mute_calls, 1, 'unmuting does not try to kill silence again');
	ok(&subs::guide_speech_allowed('answer'), 'answers speak again');
	ok(!&subs::guide_speech_allowed('action'), 'and action confirmations keep their own default');
}

for my $q ("Please don't say anything", "Mute yourself ongoing", "mute yourself",
		"don't say anything from now on", "do not talk anymore", "stop speaking ongoing") {
	my $plan = &help::speech_mute_plan($q);
	is(ref $plan, 'HASH', "plan for mute: $q");
	is($plan && $plan->{'mute'}, 1, "it mutes globally: $q");
}
for my $q ("Speak your replies again", "speak again", "unmute yourself",
		"turn your voice back on", "you can talk again", "please speak your replies again") {
	my $plan = &help::speech_mute_plan($q);
	is(ref $plan, 'HASH', "plan for unmute: $q");
	is($plan && $plan->{'mute'}, 0, "it unmutes globally: $q");
}
ok(!&help::speech_mute_plan("What's the weather?"), 'an ordinary question is not a mute phrase');
ok(!&help::speech_mute_plan("mute the music"), 'muting the music is not muting the Guide');

my $root = root();
my $guide = read_file("$root/lib/JawnOS/Domain/Guide.pm");
like($guide, qr/^sub guide_speech_muted\b/m, 'Guide.pm owns the global speech mute read');
like($guide, qr/^sub guide_speech_mute_set\b/m, 'and its write');
like($guide, qr/assistant_speech_muted/, 'stored under the synced speech mute setting');
like($guide, qr/return 0 if &guide_speech_muted\(\);/, 'the speech gate checks the global mute first');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/guide_speech_kinds guide_speech_muted guide_speech_mute_set/,
	'the global mute helpers are in the domain loader map');

my $ai = read_file("$root/lib/JawnOS/Domain/Ai.pm");
like($ai, qr/help::speech_mute_plan\(\$text\)/, 'the voice brain handles the spoken mute phrase');
like($ai, qr/guide_speech_mute_set\(\$mute_on\)/, 'and sets the global mute');
like($ai, qr/return if &subs::guide_speech_muted\(\);/, 'the watch reply path honours the global mute');

my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
like($ctrl, qr/help::speech_mute_plan\(\$question\)/, 'the typed Guide handles the same spoken mute phrase');
like($ctrl, qr/guide_speech_mute_set\(\$mute_on\)/, 'and sets the same global mute');

my $say_route = read_file("$root/lib/JawnOS/Controller/manager_misc11.pm");
like($say_route, qr/guide_speech_muted\(\)/, 'the assistant say route refuses speech while globally muted');

my $help = read_file("$root/perl/help.pl");
like($help, qr/^sub speech_mute_plan\b/m, 'the phrase planner lives in help.pl');

my $features = read_file("$root/perl/help/topics_features.pl");
like($features, qr/Please don\\'t say anything/, 'the help topic names the mute phrase');
like($features, qr/Speak your replies again/, 'and the unmute phrase');
my $inputs = read_file("$root/docs/voice-inputs.md");
like($inputs, qr/assistant_speech_muted/, 'the voice doc names the global mute setting');
my $funnel = read_file("$root/docs/voice-funnel.md");
like($funnel, qr/assistant_speech_muted/, 'the funnel doc names the global mute setting');

done_testing();
