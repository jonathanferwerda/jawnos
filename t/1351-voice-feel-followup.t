# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Feel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_health_app.pm templates/apps/health.html.ep public/js/manager/health.js perl/help/topics_apps.pl
# covers:    A spoken feeling is read with the Health window's own parser before
#            the voice model: a vague description asks its one short follow-up
#            and stores the pending context under a speaker key that outlives the
#            five-minute voice conversation; the next spoken answer merges and
#            writes with source `voice`; a clear feeling writes at once; a neutral
#            turn never calls the parser; the Health window's `health/guide_feel`
#            switch is not applied to voice; the spoken read's own
#            `health/voice_feel` switch starts on, a malformed value falls back
#            on, and an explicit `off` stops the parser, the follow-up and the
#            write while the explicit health/feel command still writes; the house
#            padlock still refuses the clip before the parser; and a stale
#            follow-up expires.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

local $ENV{HOME} = sandbox();

subs::preload($_) for qw(
	setting_grabber setting_setter rightNow device_setter update_database db_query db_insert db_select
	guide_active_character guide_conversation_key guide_memory_load guide_memory_save
	guide_character_normalize guide_character_shuffle_id
	memory_new memory_normalize memory_focus_update memory_storage_form
);
require(root() . '/lib/JawnOS/Domain/Feel.pm');
require(root() . '/lib/JawnOS/Domain/Guide.pm');
require(root() . '/lib/JawnOS/Domain/Ai.pm');

local $subs::device = 'voice-feel-followup-test';
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'voice-feel-followup-test' });
subs::update_database({});
subs::db_query('delete from settings where app = ?', 'health');
subs::db_query("delete from settings where app = ? and setting like ?", '__president', 'guide_memory_%');

our $NOW = 1_800_000_000_000;
local *subs::rightNow = sub { return $NOW };
local *subs::controller_builder = sub { return {} };
my @writes;
local *subs::health_feel_write = sub {
	my ($c, $p) = @_;
	push @writes, { %{ $p || {} } };
	return { ok => 1, appointment => { uuid => 'feel-' . scalar @writes } };
};

# The Health window's parser and merge, stubbed in Manager exactly as the
# controller defines them; every call is counted so a neutral turn can prove it
# never reached the model.
our $PARSER_CALLS = 0;
our $PARSER = sub { return { feelings => [], ask => '' } };
our @PARSE_ARGS;
package Manager;
sub health_feel_parse_for_guide {
	my ($text, $context) = @_;
	$main::PARSER_CALLS++;
	push @main::PARSE_ARGS, [ $text, $context ];
	return $main::PARSER->($text, $context);
}
sub health_feel_merge_for_guide {
	my ($context, $text) = @_;
	$context = '' unless defined $context;
	$text = '' unless defined $text;
	return $text unless length $context;
	return $context unless length $text;
	return $context . ' ' . $text;
}
package main;

sub clear_reads {
	$PARSER_CALLS = 0;
	@writes = ();
	@PARSE_ARGS = ();
}

subtest 'a neutral spoken turn never reaches the parser' => sub {
	clear_reads();
	my $meta = { chip_id => 'watch-neutral', conversation => 'v-neutral' };
	my $r = subs::_voice_feel_turn('what is the weather tomorrow?', $meta);
	is($r, undef, 'the turn is left to the model');
	is($PARSER_CALLS, 0, 'the parser model is not called');
	is(scalar @writes, 0, 'nothing is written');
};

subtest 'a hint word the parser cannot name is left to the model' => sub {
	clear_reads();
	$PARSER = sub { return { feelings => [], ask => '' } };
	my $r = subs::_voice_feel_turn('I feel like playing some music', { chip_id => 'watch-music', conversation => 'v-music' });
	is($r, undef, 'no feeling claim, so the normal voice turn answers');
	is($PARSER_CALLS, 1, 'the words did reach the parser');
	is(scalar @writes, 0, 'and nothing was guessed');
};

subtest 'a money write keeps the ledger path' => sub {
	clear_reads();
	$PARSER = sub { return { feelings => [ { feeling => 'headache' } ], ask => '' } };
	local *help::ledger_write_intent = sub { return 1 };
	my $r = subs::_voice_feel_turn('I paid twenty dollars for my headache medicine',
		{ chip_id => 'watch-ledger', conversation => 'v-ledger' });
	is($r, undef, 'the ledger intent keeps its turn');
	is($PARSER_CALLS, 0, 'the feeling parser is not called');
	is(scalar @writes, 0, 'and no feeling is written');
};

subtest 'a vague spoken feeling asks once and stores the follow-up' => sub {
	clear_reads();
	$PARSER = sub { return { feelings => [], ask => 'Where on your body does it hurt?' } };
	my $meta = { chip_id => 'watch-ask', conversation => 'v-ask' };
	my $r = subs::_voice_feel_turn('my body hurts all over', $meta);
	ok($r && $r->{'handled'}, 'the spoken turn is handled');
	is($r->{'said'}, 'Where on your body does it hurt?', 'the parser question is spoken');
	is($PARSER_CALLS, 1, 'one parse');
	is(scalar @writes, 0, 'nothing is guessed');
	my $key = subs::_voice_feel_key($meta);
	my $pending = subs::guide_memory_pending_feel_get($key);
	is(ref $pending, 'HASH', 'the follow-up is stored under the speaker key');
	is($pending->{'context'}, 'my body hurts all over', 'with the words that raised it');
	is($pending->{'ask'}, 'Where on your body does it hurt?', 'and its question');
};

subtest 'the next spoken answer survives the conversation key and writes with source voice' => sub {
	clear_reads();
	$PARSER = sub {
		return {
			feelings => [ { feeling => 'itchy_hand', subtype => 'physical', zone => 'hand_left', intensity => 50, polarity => 30 } ],
			ask => 'Shall I ask again?',
		};
	};
	# The five-minute voice conversation key has rotated; the speaker has not.
	my $meta = { chip_id => 'watch-ask', conversation => 'v-answer-new' };
	my $r = subs::_voice_feel_turn('the left one', $meta);
	ok($r && $r->{'handled'}, 'the answer is handled');
	like($r->{'said'}, qr/^Recording Itchy Hand\.$/, 'the spoken reply records it');
	ok(!defined $r->{'ask'}, 'it does not ask a second question');
	is($PARSE_ARGS[0][0], 'the left one', 'the answer is this turn\'s words');
	is($PARSE_ARGS[0][1], 'my body hurts all over', 'read against the description that asked');
	is(scalar @writes, 1, 'the feeling is written');
	is($writes[0]{'source'}, 'voice', 'from the voice path');
	is($writes[0]{'feeling'}, 'itchy_hand', 'under the parser\'s name');
	is($writes[0]{'zone'}, 'hand_left', 'with the place the answer named');
	like($writes[0]{'notes'}, qr/said out loud: my body hurts all over the left one/, 'with both phrases kept as the person\'s words');
	is(subs::guide_memory_pending_feel_get(subs::_voice_feel_key($meta)), undef, 'the follow-up is spent');
};

subtest 'a clear spoken feeling writes with no question' => sub {
	clear_reads();
	$PARSER = sub {
		return {
			feelings => [ { feeling => 'headache', subtype => 'physical', zone => 'head', kind => 'headache', intensity => 70, polarity => 20 } ],
			ask => '',
		};
	};
	my $meta = { chip_id => 'watch-clear', conversation => 'v-clear' };
	my $r = subs::_voice_feel_turn('I have a headache', $meta);
	ok($r && $r->{'handled'}, 'the feeling is noted');
	like($r->{'said'}, qr/^Recording Headache\.$/, 'the reply says what was recorded');
	ok(!defined $r->{'ask'}, 'no question is asked');
	is(scalar @writes, 1, 'one row');
	is($writes[0]{'source'}, 'voice', 'from the voice path');
	is($writes[0]{'feeling'}, 'headache', 'as a headache');
	is(subs::guide_memory_pending_feel_get(subs::_voice_feel_key($meta)), undef, 'and nothing is left waiting');
};

subtest 'the Guide window switch is not applied to the spoken path' => sub {
	clear_reads();
	$PARSER = sub {
		return { feelings => [ { feeling => 'headache', subtype => 'physical', kind => 'headache' } ], ask => '' };
	};
	subs::setting_setter({ app => 'health', setting => 'guide_feel', device => 'all', value => 'off' });
	my $text_only = subs::health_guide_feel_turn({ question => 'I have a headache', conversation => 'g-off' });
	is($text_only->{'skipped'}, 'off', 'the typed Guide read is off');
	my $meta = { chip_id => 'watch-switch', conversation => 'v-switch' };
	my $r = subs::_voice_feel_turn('I have a headache', $meta);
	ok($r && $r->{'handled'}, 'the spoken path still records');
	is($PARSER_CALLS, 1, 'and the parser was called');
	is(scalar @writes, 1, 'one spoken row');
	is($writes[0]{'source'}, 'voice', 'with source voice');
	subs::setting_setter({ app => 'health', setting => 'guide_feel', device => 'all', value => 'on' });
};

subtest 'the spoken read starts on and a malformed value falls back on' => sub {
	subs::db_query('delete from settings where app = ? and setting = ?', 'health', 'voice_feel');
	is(subs::health_voice_feel_on(), 1, 'a missing value reads on');
	subs::setting_setter({ app => 'health', setting => 'voice_feel', device => 'all', value => 'sideways' });
	is(subs::health_voice_feel_on(), 1, 'a malformed value reads on');
	subs::setting_setter({ app => 'health', setting => 'voice_feel', device => 'all', value => '' });
	is(subs::health_voice_feel_on(), 1, 'an empty value reads on');
	subs::setting_setter({ app => 'health', setting => 'voice_feel', device => 'all', value => 'off' });
	is(subs::health_voice_feel_on(), 0, 'only an explicit off reads off');
	subs::setting_setter({ app => 'health', setting => 'voice_feel', device => 'all', value => 'on' });
	is(subs::health_voice_feel_on(), 1, 'and on again');
};

subtest 'the confirmation setting asks once before a spoken feeling is recorded' => sub {
	clear_reads();
	subs::db_query('delete from settings where app = ? and setting = ?', 'health', 'voice_feel_confirm');
	is(subs::health_voice_feel_confirm_on(), 0, 'a spoken feeling records at once by default');
	subs::setting_setter({ app => 'health', setting => 'voice_feel_confirm', device => 'all', value => 'sideways' });
	is(subs::health_voice_feel_confirm_on(), 0, 'a malformed value still records at once');
	subs::setting_setter({ app => 'health', setting => 'voice_feel_confirm', device => 'all', value => 'on' });
	is(subs::health_voice_feel_confirm_on(), 1, 'the switch asks first');

	$PARSER = sub {
		return {
			feelings => [ { feeling => 'headache', subtype => 'physical', zone => 'head', kind => 'headache', intensity => 70, polarity => 20 } ],
			ask => '',
		};
	};
	my $prosody = { rms => 0.2, peak => 0.5, zcr => 0.1, seconds => 1.2, pitch_hz => 150, speaking_rate => 3.5, voiced => 0.8 };
	my $meta = { chip_id => 'watch-confirm', conversation => 'v-confirm', prosody => $prosody, prosody_source => 'recording' };
	my $r = subs::_voice_feel_turn('I have a headache', $meta);
	ok($r && $r->{'handled'}, 'the spoken turn is handled');
	is($r->{'said'}, 'Record Headache?', 'the house asks before recording');
	is(scalar @writes, 0, 'nothing is written before the yes');
	my $key = subs::_voice_feel_key($meta);
	my $pending = subs::guide_memory_pending_feel_get($key);
	is(ref $pending, 'HASH', 'the parsed feeling waits in the pending');
	ok($pending->{'confirm'}, 'marked as a confirmation');
	is($PARSER_CALLS, 1, 'the words were read once');

	# A no spends the pending and writes nothing.
	my $no = subs::_voice_feel_turn('no thanks', { chip_id => 'watch-confirm', conversation => 'v-confirm-2' });
	is($no, undef, 'a no leaves the turn to the model');
	is(scalar @writes, 0, 'and records nothing');
	is(subs::guide_memory_pending_feel_get($key), undef, 'the confirmation is spent');

	# Ask again, then yes writes with the original clip\'s prosody.
	my $r2 = subs::_voice_feel_turn('I have a headache', { chip_id => 'watch-confirm', conversation => 'v-confirm', prosody => $prosody, prosody_source => 'recording' });
	is($r2->{'said'}, 'Record Headache?', 'the house asks again on the next feeling');
	my $yes = subs::_voice_feel_turn('yes', { chip_id => 'watch-confirm', conversation => 'v-confirm-3' });
	ok($yes && $yes->{'handled'}, 'a yes records the held feeling');
	like($yes->{'said'}, qr/^Recording Headache\.$/, 'the reply says what was recorded');
	is(scalar @writes, 1, 'one row is written');
	is($writes[0]{'source'}, 'voice', 'from the voice path');
	is($writes[0]{'feeling'}, 'headache', 'under the parsed name');
	ok(ref $writes[0]{'prosody'} eq 'HASH', 'with the clip prosody from before the yes');
	is($writes[0]{'prosody_source'}, 'recording', 'and its source');
	is($PARSER_CALLS, 2, 'the yes does not call the parser again');
	subs::setting_setter({ app => 'health', setting => 'voice_feel_confirm', device => 'all', value => 'off' });
};

subtest 'the switch off stops the automatic read without consuming a follow-up' => sub {
	clear_reads();
	$PARSER = sub { die 'the parser must not run when the spoken read is off' };
	subs::setting_setter({ app => 'health', setting => 'voice_feel', device => 'all', value => 'off' });
	my $meta = { chip_id => 'watch-off', conversation => 'v-off' };
	my $r = subs::_voice_feel_turn('I have a headache', $meta);
	is($r, undef, 'the automatic read does not claim the turn');
	is($PARSER_CALLS, 0, 'the parser is not called');
	is(scalar @writes, 0, 'and nothing is written');
	my $key = subs::_voice_feel_key($meta);
	subs::guide_memory_pending_feel_set($key, {
		context => 'my head hurts', ask => 'Where does it hurt?',
		asked_at => $NOW, conversation => 'v-off',
	});
	is(subs::_voice_feel_turn('the left side', $meta), undef, 'a stored follow-up is left to the model too');
	is(ref subs::guide_memory_pending_feel_get($key), 'HASH', 'and is not consumed while the read is off');
	is($PARSER_CALLS, 0, 'still no parser');
	my $direct = subs::health_voice_feel_turn({ question => 'I have a headache' });
	is($direct->{'skipped'}, 'off', 'the wrapper reports the switch as off');
	is($PARSER_CALLS, 0, 'and calls no parser itself');
	subs::setting_setter({ app => 'health', setting => 'voice_feel', device => 'all', value => 'on' });
	is(subs::health_voice_feel_on(), 1, 'back on for the later tests');
};

subtest 'the explicit health/feel command writes even when the read is off' => sub {
	my $ai = read_file(root() . '/lib/JawnOS/Domain/Ai.pm');
	my ($turn) = $ai =~ /(sub _voice_feel_turn\b.*?)(?=^sub )/ms;
	ok(defined $turn && length $turn, 'the spoken reader body is present');
	my $gate_at = index($turn, 'health_voice_feel_on');
	my $take_at = index($turn, 'guide_memory_pending_feel_take($key)');
	ok($gate_at >= 0 && $take_at >= 0 && $gate_at < $take_at,
		'the switch is read before a stored follow-up is taken');

	my ($brain) = $ai =~ /(sub _voice_brain_turn \{.*?)(?=^sub |\z)/ms;
	ok(defined $brain && length $brain, 'the voice brain body is present');
	my $start = index($brain, '# A feeling is a private record');
	my $end = index($brain, '# The app-action bridge');
	ok($start >= 0 && $end > $start, 'the direct health/feel branch is present');
	my $explicit = substr($brain, $start, $end - $start);
	like($explicit, qr/health_feel_write\(/, 'it writes the feeling directly');
	unlike($explicit, qr/health_voice_feel_on/, 'and the spoken-read switch never gates it');
};

subtest 'a failed parser leaves the turn to the existing direct write' => sub {
	clear_reads();
	$PARSER = sub { return undef };
	my $r = subs::_voice_feel_turn('my arm is sore', { chip_id => 'watch-fail', conversation => 'v-fail' });
	is($r, undef, 'no feeling claim from a failed read');
	is($PARSER_CALLS, 1, 'the parser was tried');
	is(scalar @writes, 0, 'nothing is written by the parser path');
};

subtest 'a stale spoken follow-up expires' => sub {
	clear_reads();
	$PARSER = sub { return { feelings => [ { feeling => 'headache' } ], ask => '' } };
	my $meta = { chip_id => 'watch-stale', conversation => 'v-stale' };
	my $key = subs::_voice_feel_key($meta);
	subs::guide_memory_pending_feel_set($key, {
		context => 'my head hurts', ask => 'Where does it hurt?',
		asked_at => $NOW - 601_000, conversation => 'v-stale',
	});
	my $r = subs::_voice_feel_turn('the left side', $meta);
	is($r, undef, 'the old question cannot claim a later turn');
	is($PARSER_CALLS, 0, 'and a neutral answer does not reach the parser');
	is(scalar @writes, 0, 'nothing is written');
	is(subs::guide_memory_pending_feel_get($key), undef, 'the stale question is dropped');
};

subtest 'the house padlock refuses the clip before the parser' => sub {
	clear_reads();
	$PARSER = sub { die 'the parser must not run while the house is locked' };
	my $feel_calls = 0;
	local *Manager::padlock_global_locked = sub { return 1 };
	local *subs::whisper_transcribe = sub { return 'my body hurts all over' };
	local *subs::voice_last_reply_store = sub { return 1 };
	local *subs::watch_reply = sub { return 1 };
	local *subs::say_it = sub { return 1 };
	local *subs::voice_clip_ack = sub { return 1 };
	local *subs::_voice_feel_turn = sub { $feel_calls++; return undef };
	my $r = subs::voice_ingest('raw', { voice => 'hey_jawn', chip_id => 'watch-locked', ts => 1_700_000_000_000 });
	is(ref $r eq 'HASH' ? $r->{'status'} : '', 'locked', 'the house padlock refuses the clip');
	is($feel_calls, 0, 'the feeling reader is never reached');
	is($PARSER_CALLS, 0, 'and neither is the parser');
};

subtest 'the wiring is the same parser, the speaker-keyed follow-up and the help words' => sub {
	my $ai = read_file(root() . '/lib/JawnOS/Domain/Ai.pm');
	like($ai, qr/sub _voice_feel_turn/, 'the voice path has its spoken feeling reader');
	like($ai, qr/sub _voice_feel_key/, 'keyed to the speaker');
	like($ai, qr/guide_memory_pending_feel_take\(\$key\)/, 'the stored follow-up is taken by speaker key');
	like($ai, qr/health_voice_feel_turn\(\{/, 'and read by the Health parser wrapper');
	my $feel_at = index($ai, 'my $feel_turn = eval { &subs::_voice_feel_turn');
	my $model_at = index($ai, "my (\$model, \$fallback) = &subs::ai_role_models('help_assistant')");
	ok($feel_at >= 0 && $model_at >= 0 && $feel_at < $model_at,
		'the feeling reader runs before the voice model');

	my $feel = read_file(root() . '/lib/JawnOS/Domain/Feel.pm');
	like($feel, qr/sub _feel_turn_read/, 'the Guide and voice turns share one reader');
	like($feel, qr/sub health_voice_feel_turn/, 'the voice wrapper is public');
	like($feel, qr/source => 'voice'/, 'and writes with source voice');
	like($feel, qr/fallback_rules => 0/, 'with no switch-gated rule fallback');
	like($feel, qr/sub health_voice_feel_on\b/, 'the automatic spoken read has its own switch');
	like($feel, qr/health_voice_feel_on\(\)/, 'and the wrapper reads it');

	my $topic = read_file(root() . '/perl/help/topics_apps.pl');
	like($topic, qr/A feeling you say out loud to the watch or the deck is read by the same parser/, 'the help topic names the spoken read');
	like($topic, qr/spoken record does not depend on this tick/, 'and says it is independent of the Guide switch');

	unless (defined &subs::provides) { require JawnOS::Domain::Loader }
	for my $sub (qw(health_voice_feel_confirm_on _feel_confirm_yes _feel_confirm_apply)) {
		ok(subs::provides($sub), "$sub is registered in the domain loader");
	}
};

subtest 'the switch is wired through the Mood panel' => sub {
	my $controller = read_file(root() . '/lib/JawnOS/Controller/manager_health_app.pm');
	like($controller, qr/sub _health_voice_feel_on\b/, 'the controller has the gate');
	like($controller, qr/op eq 'voice_feel'/, 'and saves the switch');
	like($controller, qr/voice_feel => /, 'and passes it to the page');

	my $template = read_file(root() . '/templates/apps/health.html.ep');
	like($template, qr/id="health_voice_feel"/, 'the Mood panel carries the switch');
	like($template, qr/Read my mood from[\s\S]*Spoken turns/, 'in the on-screen words');

	my $js = read_file(root() . '/public/js/manager/health.js');
	like($js, qr/#health_voice_feel/, 'the script posts the Sources group');
	like($js, qr/op: 'feel_sources'/, 'as the one feel_sources op');

	my $topic = read_file(root() . '/perl/help/topics_apps.pl');
	like($topic, qr/Spoken turns ticks whether a spoken turn is read/, 'the help topic names the switch');
	like($topic, qr/still writes it/, 'and says the explicit command still writes');
	like($topic, qr/Ask before recording a spoken feeling/, 'and names the confirmation setting');

	like($controller, qr/\$op eq 'voice_feel_confirm'/, 'the controller saves the confirmation setting');
	like($controller, qr/voice_feel_confirm =>/, 'and passes it to the page');
	like($template, qr/id="health_voice_feel_confirm"/, 'the Mood panel draws the confirmation switch');
	like($js, qr/#health_voice_feel_confirm/, 'the script posts the confirmation switch');
	like($js, qr/op: 'voice_feel_confirm'/, 'as the voice_feel_confirm op');
};

done_testing();
