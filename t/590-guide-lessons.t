# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm perl/help.pl qa/coding_night/agent-index.md
# covers:    The Guide's first learning loop on top of the turn ledger.
#           guide_turn_lessons reads only successful turns (verdict 1 or outcome
#           confirmed; never verdict 0 or failed/undone, legacy good allowed),
#           needs a non-empty answer, and renders a bounded prompt block that
#           names no action_args or error. guide_rule_candidates groups repeated
#           good or bad question shapes and returns rules without writing one.
#           The ask and act prompts append the block, and GET
#           /manager/help/lessons returns it with the candidates, read-only.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json);
use JawnOSTest;

require './perl/help.pl';

# The domain layer is lazy: load the real definitions before anything stubs or
# calls them. The controller is a package Manager file like t/586's subject.
subs::preload($_) for qw(
	guide_turn_open guide_turn_recent guide_turn_lessons guide_rule_candidates
	guide_rules_read update_database
);
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# The sandbox database is a snapshot, so force one schema pass: it proves the
# new commands are idempotent and guarantees guide_turn exists.
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-lessons-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::setting_deleter({ app => '__president', setting => 'guide_rules' });

sub lesson_lines {
	my ($block) = @_;
	return () unless defined $block && length $block;
	my @lines = ($block =~ /^- Q: /mg);
	return @lines;
}

# --------------------------------------------------------------- the fixtures
my $t = 1800000000000;
my %turn = (
	topic => 'music', window_app => 'music', conversation => 'c1',
);
subs::guide_turn_open({ %turn, surface => 'ask', path => 'model',
	timestamp => $t + 100, question => 'how do I play music?',
	answer => 'Open Music, choose a song and press Play.', verdict => 1 });
subs::guide_turn_open({ %turn, surface => 'act', path => 'model',
	timestamp => $t + 95, question => 'start the jazz playlist',
	answer => 'Started the Jazz playlist.', outcome => 'confirmed' });
subs::guide_turn_open({ %turn, surface => 'ask', path => 'model',
	timestamp => $t + 90, question => 'what is on the music queue?',
	answer => 'The queue shows the next songs.', verdict => 1 });
subs::guide_turn_open({ %turn, surface => 'ask', path => 'model',
	timestamp => $t + 85, question => 'pause the music',
	answer => 'Press the pause button.', verdict => 1 });
# bad and failed turns answer, but must never teach the Guide
subs::guide_turn_open({ %turn, surface => 'ask', path => 'model',
	timestamp => $t + 80, question => 'why is music broken?',
	answer => 'You must reinstall everything.', verdict => 0 });
subs::guide_turn_open({ %turn, surface => 'act', path => 'model',
	timestamp => $t + 75, question => 'open music',
	answer => 'It should have opened.', verdict => 1, outcome => 'failed' });
subs::guide_turn_open({ %turn, surface => 'act', path => 'model',
	timestamp => $t + 70, question => 'delete the playlist',
	answer => 'Deleted the playlist.', verdict => 1, outcome => 'undone' });
# a legacy good row is allowed
subs::guide_turn_open({ surface => 'legacy', path => 'legacy', topic => 'mail',
	timestamp => $t + 65, question => 'how do I send mail?',
	answer => 'Open Mail and press Compose.', verdict => 1 });
# a good turn with no answer is not usable as a lesson
subs::guide_turn_open({ %turn, surface => 'ask', path => 'model',
	timestamp => $t + 60, question => 'silent success', answer => '', verdict => 1 });
# whitespace is collapsed
subs::guide_turn_open({ %turn, topic => 'wash', window_app => 'wash',
	surface => 'ask', path => 'model', timestamp => $t + 55,
	question => "how do I\n  fold   laundry?", answer => "Fold\n\n the  laundry.", verdict => 1 });
# only question and answer are read, never action_args or error
subs::guide_turn_open({ %turn, topic => 'leak', window_app => 'leak',
	surface => 'act', path => 'model', timestamp => $t + 50,
	question => 'how do I wrap a parcel?', answer => 'Use paper and tape.',
	action_args => { app => 'LEAKARG' }, error => 'LEAKERROR', verdict => 1 });
my $long_q = 'q' x 500;
my $long_a = 'a' x 900;
for my $i (1 .. 5) {
	subs::guide_turn_open({ surface => 'ask', path => 'model', topic => 'long',
		timestamp => $t + 45 - $i, question => "$long_q $i", answer => "$long_a $i",
		verdict => 1 });
}

# --------------------------------------------------------------- lessons
my $music = subs::guide_turn_lessons({ topic => 'music', limit => 5 });
like($music, qr/^Earlier answers that worked for this person/, 'the lessons block has its header');
like($music, qr/Open Music, choose a song and press Play\./, 'a good verdict is included');
like($music, qr/Started the Jazz playlist\./, 'a confirmed outcome is included');
unlike($music, qr/reinstall/, 'a bad verdict is excluded');
unlike($music, qr/It should have opened\./, 'a failed outcome is excluded even with verdict 1');
unlike($music, qr/Deleted the playlist\./, 'an undone outcome is excluded');
unlike($music, qr/silent success/, 'a success with an empty answer is skipped');
is(scalar lesson_lines($music), 4, 'the four good music answers are all shown');

# The legacy row is a success and is scoped by its topic.
my $mail = subs::guide_turn_lessons({ topic => 'mail' });
like($mail, qr/Open Mail and press Compose\./, 'a legacy good row is included');
unlike($mail, qr/Open Music/, 'a topic scope keeps other topics out');

# Keywords, window app and conversation are exact scopes of their own.
my $kw = subs::guide_turn_lessons({ keywords => 'send mail' });
like($kw, qr/Open Mail and press Compose\./, 'keywords reach the legacy row');
unlike($kw, qr/Open Music/, 'keywords exclude an unrelated topic');
is(subs::guide_turn_lessons({ keywords => 'yes' }), '', 'a one-word turn has no lessons');
like(subs::guide_turn_lessons({ topic => 'music', window_app => 'music' }),
	qr/Open Music/, 'a window app scope keeps the matching window');
is(subs::guide_turn_lessons({ topic => 'music', window_app => 'mail' }), '',
	'a window app scope excludes another window');
my $conv = subs::guide_turn_lessons({ conversation => 'c1', limit => 5 });
ok(scalar lesson_lines($conv) >= 1, 'a conversation scope still finds its turns');

# Limit and character caps.
is(scalar lesson_lines(subs::guide_turn_lessons({ topic => 'music', limit => 1 })), 1,
	'limit 1 yields one example');
is(scalar lesson_lines(subs::guide_turn_lessons({ topic => 'music', limit => 99 })), 4,
	'limit is capped at the five-row maximum');
my $long = subs::guide_turn_lessons({ topic => 'long', limit => 5 });
cmp_ok(length($long), '<=', 1200, 'the block is bounded to about 1200 characters');
my @long_lines = ($long =~ /^- Q: (.*?) A: (.*)$/mg);
ok(scalar @long_lines >= 1, 'at least one long example fits');
for (my $i = 0; $i < @long_lines; $i += 2) {
	cmp_ok(length($long_lines[$i]), '<=', 200, 'a question is clipped to 200 characters');
	cmp_ok(length($long_lines[$i + 1]), '<=', 400, 'an answer is clipped to 400 characters');
}

# Whitespace is collapsed and private payloads never appear.
my $wash = subs::guide_turn_lessons({ topic => 'wash' });
like($wash, qr/Q: how do I fold laundry\? A: Fold the laundry\./,
	'whitespace and newlines are collapsed');
my $leak = subs::guide_turn_lessons({ topic => 'leak' });
like($leak, qr/Use paper and tape\./, 'the answer is shown');
unlike($leak, qr/LEAKARG/, 'action_args never reach the block');
unlike($leak, qr/LEAKERROR/, 'an error never reaches the block');
is(subs::guide_turn_lessons({ topic => 'no-such-topic' }), '',
	'a scope with nothing usable returns an empty block');

# --------------------------------------------------------------- rule candidates
subs::db_query('delete from guide_turn');
for my $i (1 .. 3) {
	subs::guide_turn_open({ surface => 'ask', path => 'model', topic => 'music',
		timestamp => $t + 30 - $i, question => 'how do I play music?',
		answer => 'Open Music and press Play.', verdict => 1 });
}
for my $i (1 .. 2) {
	subs::guide_turn_open({ surface => 'ask', path => 'model', topic => 'music',
		timestamp => $t + 20 - $i, question => 'why is music broken?',
		answer => 'Reinstall it.', verdict => 0 });
}
for my $i (1 .. 2) {
	subs::guide_turn_open({ surface => 'ask', path => 'model', topic => 'mail',
		timestamp => $t + 10 - $i, question => 'how do I send mail?',
		answer => 'Open Mail and press Compose.', verdict => 0 });
}
my $rules_before = subs::guide_rules_read();
my $cand = subs::guide_rule_candidates();
is(ref $cand, 'ARRAY', 'the candidates are an arrayref');
cmp_ok(scalar @{$cand}, '<=', 10, 'the candidate list is bounded to ten');
my ($good_c) = grep { ($_->{'app'} // '') eq 'music' && ($_->{'good'} // 0) >= 2
	&& join(' ', @{ $_->{'match'} }) =~ /play music/ } @{$cand};
ok($good_c, 'a repeated good pattern becomes a candidate');
is($good_c->{'good'}, 3, 'the candidate counts its good turns');
like($good_c->{'rule'}, qr/steps that worked/, 'a good group suggests the working steps');
is($good_c->{'evidence'}, ($good_c->{'good'} // 0) + ($good_c->{'bad'} // 0),
	'evidence is the whole group');
my ($bad_c) = grep { ($_->{'app'} // '') eq 'music' && ($_->{'bad'} // 0) >= 2
	&& join(' ', @{ $_->{'match'} }) =~ /music broken/ } @{$cand};
ok($bad_c, 'a repeated bad pattern becomes a candidate');
like($bad_c->{'rule'}, qr/avoid the answer that failed/, 'a bad group suggests avoiding it');
my ($mail_c) = grep { ($_->{'app'} // '') eq 'mail' } @{$cand};
ok($mail_c && $mail_c->{'bad'} >= 2, 'a different topic is grouped on its own');
is_deeply(subs::guide_rules_read(), $rules_before,
	'candidates are a read and write no rule');

# --------------------------------------------------------------- the act prompt
my $act_prompt = help::actions_prompt(undef, 0, 'play music');
like($act_prompt, qr/Earlier answers that worked for this person/,
	'the act prompt carries the lessons block');
like($act_prompt, qr/Open Music and press Play\./, 'with the answer that worked');
my $plain = help::actions_prompt(undef, 0, '');
unlike($plain, qr/Earlier answers that worked/, 'a turn with no words carries no block');

# --------------------------------------------------------------- the ask prompt
{
	package GuideLessonsTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

{
	my $seen_system = '';
	local *subs::rightNow = sub { $t };
	local *subs::device_setter = sub { 'computer' };
	local *subs::setting_grabber = sub { undef };
	local *subs::ai_role_thinking_effective = sub { 0 };
	local *subs::guide_turn_prune = sub { 0 };
	local *subs::evaluation_model_call_with_fallback = sub {
		my ($model, $fallback, $system) = @_;
		$seen_system = $system;
		return ('Here are the steps.', undef);
	};
	local *subs::render_in_subprocess = sub {
		my ($cc, $job, $cb) = @_;
		$cb->($cc, $job->());
	};
	my $c = GuideLessonsTestController->new(param => {
		model => 'qwen3:8b', question => 'play music', context => '{}',
	});
	Manager::action_34687($c);
	like($seen_system, qr/Earlier answers that worked for this person/,
		'the ask prompt carries the lessons block');
	like($seen_system, qr/Open Music and press Play\./, 'with the answer that worked');
	is($c->{'rendered'}->{'answer'}, 'Here are the steps.', 'the answer still comes back');
}

# --------------------------------------------------------------- the lessons route
{
	my $c = GuideLessonsTestController->new(param => { topic => 'music' });
	Manager::action_37716($c);
	my $out = $c->{'rendered'};
	is($out->{'ok'}, 1, 'the lessons route answers ok');
	like($out->{'lessons'}, qr/Earlier answers that worked/, 'it returns the lessons block');
	is(ref $out->{'candidates'}, 'ARRAY', 'and the candidate array');
	ok((grep { ($_->{'app'} // '') eq 'music' } @{ $out->{'candidates'} }),
		'the candidates carry the repeated topic');
}

{
	require 'JawnOS/Routes.pm';
	my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
	is($route{'get /manager/help/lessons'}, 'action_37716', 'the lessons route names its action');
	ok(defined &Manager::action_37716, 'the lessons action exists');
	my $loader = read_file(root() . '/lib/JawnOS/Domain/Loader.pm');
	like($loader, qr/\bguide_turn_lessons\b/, 'the loader exposes guide_turn_lessons');
	like($loader, qr/\bguide_rule_candidates\b/, 'the loader exposes guide_rule_candidates');
}

done_testing();
