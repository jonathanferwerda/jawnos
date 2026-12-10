# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm
# covers:    The voice conversation window and the lessons plumbing. A spoken
#           turn reuses one conversation id for five quiet minutes, hands the
#           recent turns back as a prompt block, appends the learned lessons and
#           action hint, and `voice_brain` records every handled turn in the
#           Guide ledger with the conversation; a plain read is not marked good
#           automatically, while an action that landed is. The in-conversation
#           reset ("new topic", "start over", a bare "forget that") matches the
#           whole line only, as the screens do, so "forget that rule" and
#           "start over with the music" stay with the guide.

use strict;
use warnings;
use utf8;
no warnings 'redefine';
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

binmode Test::More->builder->output,         ':encoding(UTF-8)';
binmode Test::More->builder->failure_output, ':encoding(UTF-8)';

# Load the domain modules before anything localises their subs: a module defines
# its real subs when it loads, and a stub must land only after that.
require JawnOS::Domain::Loader;
subs::preload($_) for qw(
	voice_conversation_for voice_conversation_prompt voice_lessons_prompt
	voice_brain _voice_new_conversation_asked
	guide_turn_open guide_turn_recent guide_turn_lessons
	guide_turn_action_hint guide_turn_prune
);

my $NOW = 1_766_000_000_000;

# ---------------------------------------------------------------- conversation window
{
	my $n = 0;
	my %cache;
	local *subs::rightNow = sub { return $NOW };
	local *subs::random_string_creator = sub { return 'conv' . (++$n) };
	local *subs::cache_get = sub {
		my ($p) = @_;
		my $key = join '|', map { $p->{$_} // '' } qw(app context subcontext);
		return $cache{$key};
	};
	local *subs::cache_set = sub {
		my ($p, $row) = @_;
		my $key = join '|', map { $p->{$_} // '' } qw(app context subcontext);
		$cache{$key} = { %{$row} };
		return 1;
	};

	my $meta = { chip_id => 'watch-conv' };
	my $first = subs::voice_conversation_for($meta);
	my $second = subs::voice_conversation_for($meta);
	is($second, $first, 'a second turn inside the window reuses the conversation');
	is($n, 1, 'only one conversation id was minted');

	$NOW += 300_001;
	my $after = subs::voice_conversation_for($meta);
	isnt($after, $first, 'five quiet minutes start a new conversation');

	my $forced = subs::voice_conversation_for($meta, { force_new => 1 });
	isnt($forced, $after, 'force_new starts a new conversation on demand');
}

# ---------------------------------------------------------------- supplied conversation
{
	my $n = 0;
	my %cache;
	local *subs::rightNow = sub { return $NOW };
	local *subs::random_string_creator = sub { return 'conv' . (++$n) };
	local *subs::cache_get = sub { return };
	local *subs::cache_set = sub { return 1 };

	my $meta = { chip_id => 'watch-given', conversation => 'given-1' };
	is(subs::voice_conversation_for($meta), 'given-1', 'a supplied conversation is returned unchanged');
	isnt(subs::voice_conversation_for($meta, { force_new => 1 }), 'given-1',
		'force_new ignores the supplied conversation');
	ok($n > 0, 'force_new minted a fresh id');
}

# ---------------------------------------------------------------- new topic
# The reset is a whole line, as the screens match it: "forget that rule" is a
# request about a rule and "start over with the music" is a media command, and
# neither may rotate the speaker's conversation.
{
	my @yes = (
		'new topic', 'New topic.', 'new conversation', 'start over',
		'okay, start over', "let's start over", 'fresh start',
		'forget that', 'forget that please', 'hey jawn new topic',
		'jawn, new topic now', 'Okay. New topic.',
	);
	my @no = (
		'forget that rule', 'start over with the music', 'new topic idea',
		'what did I just ask', 'forget this rule please', '',
	);
	ok(subs::_voice_new_conversation_asked($_), "the reset is read from '$_'") for @yes;
	ok(!subs::_voice_new_conversation_asked($_), "...and not from '$_'") for @no;
	ok(!subs::_voice_new_conversation_asked(undef), 'undef is not a reset');
}

# The brain's reset branch asks the matcher rather than a loose inline regex.
{
	my $root = JawnOSTest::root();
	my $ai = read_file("$root/lib/JawnOS/Domain/Ai.pm");
	my ($turn) = $ai =~ /(sub _voice_brain_turn \{.*?)(?=^sub |\z)/ms;
	ok($turn, 'the voice turn body is found');
	like($turn, qr/\Q&subs::_voice_new_conversation_asked\E/,
		'the reset branch uses the whole-line matcher');
	unlike($turn, qr/forget\\s\+\(\?:that\|this\|it\)/,
		'the loose inline "forget that" regex is gone');
}

# ---------------------------------------------------------------- prompt block
{
	local *subs::guide_turn_recent = sub { return [] };
	is(subs::voice_conversation_prompt('', 'hi'), '', 'no conversation is no block');
	is(subs::voice_conversation_prompt(undef, 'hi'), '', 'an undef conversation is no block');
	is(subs::voice_conversation_prompt('conv1', 'hi'), '', 'a conversation with no rows is no block');

	# guide_turn_recent returns newest first; the memory window reverses it so the
	# newest USER line is last.
	my $rows = [
		{ question => 'and tomorrow?',        answer => 'Rain all day.' },
		{ question => 'what is the weather?', answer => 'Cold and clear.' },
	];
	local *subs::guide_turn_recent = sub {
		my ($args) = @_;
		is($args->{'conversation'}, 'conv1', 'recent asks for this conversation');
		is($args->{'limit'}, 6, 'recent asks for six turns');
		return $rows;
	};

	my $block = subs::voice_conversation_prompt('conv1', 'what is the weather?');
	like($block, qr/CONVERSATION MEMORY/, 'the block carries a header');
	like($block, qr/\QUSER: what is the weather?\E/, 'the earlier user line is present');
	like($block, qr/\QUSER: and tomorrow?\E/, 'the newest user line is present');
	like($block, qr/\QANSWERED: Cold and clear.\E/, 'an earlier answer is present');

	my $older = index($block, 'USER: what is the weather?');
	my $newer = index($block, 'USER: and tomorrow?');
	ok($older >= 0 && $newer > $older, 'the newest USER line comes last');
}

# ---------------------------------------------------------------- lessons and hint
{
	my ($lesson_args, $hint_args);
	local *subs::guide_turn_lessons = sub {
		my ($args) = @_;
		$lesson_args = $args;
		return 'LESSON-ONE';
	};
	local *subs::guide_turn_action_hint = sub {
		my ($args) = @_;
		$hint_args = $args;
		return 'HINT-ONE';
	};

	my $out = subs::voice_lessons_prompt({ id => 'weather', app => 'weather' }, 'is it cold out');
	like($out, qr/LESSON-ONE/, 'the learned lessons are appended');
	like($out, qr/HINT-ONE/, 'the action hint is appended');
	is($lesson_args->{'topic'}, 'weather', 'lessons are asked for the scope topic');
	is($lesson_args->{'keywords'}, 'is it cold out', 'lessons are asked with the words');
	is($hint_args->{'question'}, 'is it cold out', 'the hint is asked with the words');
	is($hint_args->{'window_app'}, 'weather', 'the hint knows the scope app');
}

# ---------------------------------------------------------------- voice_brain wrapper
{
	my ($seen_meta, $captured);
	local *subs::rightNow = sub { return $NOW };
	local *subs::voice_conversation_for = sub { return 'conv-wrapper' };
	local *subs::voice_controls_for = sub { return { level => 'full', types => {} } };
	local *subs::_voice_brain_turn = sub {
		my ($text, $meta) = @_;
		$seen_meta = $meta;
		return { handled => 1, action => 'funnel', said => 'It is 4 degrees.' };
	};
	local *subs::guide_turn_open = sub {
		my ($row) = @_;
		$captured = $row;
		return 1;
	};
	local *subs::guide_turn_prune = sub { return 1 };

	my $meta = { chip_id => 'watch-test' };
	my $result = subs::voice_brain('weather', $meta);
	ok($result && $result->{'handled'}, 'the turn is handled');
	is($seen_meta, $meta, '_voice_brain_turn received the meta');
	is($meta->{'conversation'}, 'conv-wrapper', 'the conversation is carried on the meta');
	is(ref $captured, 'HASH', 'the handled turn was recorded');

	is($captured->{'surface'}, 'voice', 'the ledger row is a voice turn');
	is($captured->{'path'}, 'voice_brain', 'the ledger row names the voice path');
	is($captured->{'device'}, 'watch-test', 'the ledger row names the device');
	is($captured->{'question'}, 'weather', 'the ledger row keeps the question');
	is($captured->{'answer'}, 'It is 4 degrees.', 'the ledger row keeps the answer');
	is($captured->{'conversation'}, 'conv-wrapper', 'the ledger row carries the conversation');
	is($captured->{'action'}, 'funnel', 'the ledger row names the action');
	ok(!defined $captured->{'verdict'}, 'a plain read is not marked good automatically');
	ok(!defined $captured->{'action_ok'}, 'and carries no action success flag');
}

# ---------------------------------------------------------------- a landed action
{
	my $captured;
	local *subs::rightNow = sub { return $NOW };
	local *subs::voice_conversation_for = sub { return 'conv-act' };
	local *subs::voice_controls_for = sub { return { level => 'full', types => {} } };
	local *subs::_voice_brain_turn = sub {
		return { handled => 1, action => 'app', said => 'Added milk.',
			app_action => { ok => 1, app => 'market', kind => 'write' } };
	};
	local *subs::guide_turn_open = sub { my ($row) = @_; $captured = $row; return 1 };
	local *subs::guide_turn_prune = sub { return 1 };
	my $result = subs::voice_brain('add milk', { chip_id => 'watch-test' });
	ok($result && $result->{'handled'}, 'the app turn is handled');
	is($captured->{'action'}, 'app', 'the ledger row names the app action');
	is($captured->{'action_app'}, 'market', 'and the app it touched');
	is($captured->{'verdict'}, 1, 'a landed action records a worked verdict');
	is($captured->{'action_ok'}, 1, 'and an action success flag');
}

# ---------------------------------------------------------------- untrusted action
{
	my $captured;
	local *subs::rightNow = sub { return $NOW };
	local *subs::voice_conversation_for = sub { return 'conv-say' };
	local *subs::voice_controls_for = sub { return { level => 'full', types => {} } };
	local *subs::_voice_brain_turn = sub { return { handled => 1, action => 'say', said => 'Hello.' } };
	local *subs::guide_turn_open = sub {
		my ($row) = @_;
		$captured = $row;
		return 1;
	};
	local *subs::guide_turn_prune = sub { return 1 };

	my $result = subs::voice_brain('say hello', { chip_id => 'watch-test' });
	ok($result && $result->{'handled'}, 'the say turn is handled');
	is($captured->{'action'}, 'say', 'the untrusted action is recorded');
	ok(!defined $captured->{'verdict'}, 'an untrusted action records no verdict');
	ok(!$captured->{'action_ok'}, 'and no action success flag');
}

done_testing();
