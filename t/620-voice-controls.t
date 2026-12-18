# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Manager/Part29.pm templates/embedded/body.html.ep perl/help/topics_features.pl perl/help/topics_configure.pl

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);

require './lib/JawnOS/Domain/VoiceFunnel.pm';
require './perl/help.pl';

# The per-device voice controls are read straight from the operator door at
# voice time. A missing setting keeps the old behaviour: full level, every type
# on, so upgrading a house never narrows a device on its own.

my $json_answers = '{"__specs":{"voice_level":"answers","voice_type_comms":"off","voice_type_remote":"off"}}';

{
	local *subs::embedded_operator_door = sub { return $json_answers };
	my $controls = subs::voice_controls_for('watch', 'chip123');
	is($controls->{'level'}, 'answers', 'the stored level is read back');
	is($controls->{'types'}->{'comms'}, 0, 'a type marked off is off');
	is($controls->{'types'}->{'remote'}, 0, 'each voice_type_* switch is read separately');
	is($controls->{'types'}->{'records'}, 1, 'an unset type stays on');
	is($controls->{'types'}->{'system'}, 1, 'and so does every other unset type');
}

{
	local *subs::embedded_operator_door = sub { return '{}' };
	my $controls = subs::voice_controls_for('teletype', 'chip456');
	is($controls->{'level'}, 'full', 'no setting means the full level');
	is_deeply($controls->{'types'},
		{ map { $_ => 1 } qw(records apps media comms house system generate remote) },
		'and every type on, matching the old behaviour');
}

# ---- what an action may do ------------------------------------------------
my %all_on = map { $_ => 1 } qw(records apps media comms house system generate remote);
my $answers = { level => 'answers', types => { %all_on } };
my $act     = { level => 'act',     types => { %all_on } };
my $full    = { level => 'full',    types => { %all_on } };

ok(!subs::voice_action_allowed($answers, { app => 'email', kind => 'write' }),
	'a comms write is refused at answers');
ok(subs::voice_action_allowed($act, { app => 'email', kind => 'write' }),
	'and allowed at answers and app changes');
ok(!subs::voice_action_allowed($act, { app => 'embedded', kind => 'write' }),
	'a system write is refused at answers and app changes');
ok(subs::voice_action_allowed($full, { app => 'embedded', kind => 'write' }),
	'and allowed at everything');
ok(subs::voice_action_allowed($answers, { app => 'embedded', kind => 'read' }),
	'a system read is allowed at answers when its type is on');

# ---- what a verb may do ---------------------------------------------------
ok(!subs::voice_verb_allowed($answers, 'open_app'), 'open_app is refused at answers');
ok(subs::voice_verb_allowed($act, 'open_app'), 'and allowed at answers and app changes');
ok(!subs::voice_verb_allowed($act, 'remote'), 'a remote verb is refused before everything');
ok(!subs::voice_verb_allowed($act, 'generate'), 'and so is generation');
ok(subs::voice_verb_allowed($full, 'remote'), 'remote is allowed at everything');
ok(subs::voice_verb_allowed($full, 'generate'), 'and so is generation');
ok(!subs::voice_verb_allowed($act, 'my_learned_verb'),
	'a learned or unknown verb is refused unless everything is allowed');
ok(subs::voice_verb_allowed($full, 'my_learned_verb'),
	'and allowed at everything when its type is on');
ok(!subs::voice_verb_allowed($act, 'remember_rule'),
	'a rule write is a system action, refused before everything');
ok(subs::voice_verb_allowed($full, 'remember_rule'),
	'and allowed at everything');
ok(!subs::voice_verb_allowed($answers, 'close_windows'),
	'closing windows is a write, refused at answers');
ok(subs::voice_verb_allowed($act, 'close_windows'),
	'and allowed at answers and app changes');
ok(subs::voice_verb_allowed($answers, 'data'), 'the general data read is a read allowed at answers');
ok(!subs::voice_verb_allowed({ level => 'full', types => { %all_on, records => 0 } }, 'data'),
	'and the records Voice control is its ceiling');

# ---- the prompt is honest --------------------------------------------------
# A voice prompt must not name an action its device cannot run: the executor
# would refuse it, and the model would have been told a lie.
{
	my $scope = { ok => 1, id => 'email', app => 'email', title => 'Email', briefing => 'Email.' };
	my $answers_block = subs::voice_funnel_prompt_block($scope, $answers);
	like($answers_block, qr/APP ACTIONS for email/, 'the scoped prompt lists the app actions it may use');
	like($answers_block, qr/"count" \(read\)/, 'a read action is offered at Answers only');
	unlike($answers_block, qr/"send" \(write\)/, 'a write action is not offered at Answers only');
	my $full_block = subs::voice_funnel_prompt_block($scope, $full);
	like($full_block, qr/"send" \(write\)/, 'and is offered at Everything');
	my $contract_block = subs::voice_funnel_prompt_block($scope, $full, '', 1);
	like($contract_block, qr/"count" \(read\)/, 'the contract voice block names a read action');
	my $answers_contract = subs::voice_funnel_prompt_block($scope, $answers, '', 1);
	unlike($answers_contract, qr/"send" \(act\)/, 'and the contract voice block hides a write at Answers only');
}

# ---- the two surfaces -----------------------------------------------------
my $body = read_file('templates/embedded/body.html.ep');
like($body, qr/&subs::ui\('Voice'\)/, 'the embedded panel names the Voice card');
like($body, qr/setting="voice_level"/, 'it carries the level select');
for my $type (qw(records apps media comms house system generate remote)) {
	like($body, qr/setting="voice_type_\Q$type\E"/, "and the $type type checkbox");
}
unlike($body, qr/voice_type_[a-z]+[^>]*push="now_me"/,
	'no voice control asks for a Now Me push: the answer machine reads it server-side');

my $configure = read_file('perl/help/topics_configure.pl');
like($configure, qr/Voice controls/, 'the Embedded topic names Voice controls');
like($configure, qr/next thing the device hears|next spoken request/,
	'and says when a change takes effect');

my $features = read_file('perl/help/topics_features.pl');
like($features, qr/Voice controls/, 'the Voice topic names the per-device controls');
like($features, qr/new topic/, 'and the way to start a fresh conversation');
like($features, qr/five minutes/, 'and the quiet window that ends a conversation');
like($features, qr/what did I just ask/i, 'and the last-question question');

done_testing();
