# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm perl/help.pl
# covers:    The Guide's learned action connection. From the turns the person
#           rated good (or that worked), guide_turn_action_hint compares the words
#           of a new question with the words of each successful acting turn and
#           names the action that won. A thumbs-down, a failed or undone outcome
#           and a row with no action never teach it; the hint carries no earlier
#           answer, error or action_args. The prompt appends it beside the lessons
#           block, so a money question starts on the money verb instead of find.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/help.pl';

subs::preload($_) for qw(
	guide_turn_open guide_turn_recent guide_turn_action_hint guide_turn_lessons
	update_database
);
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-learn-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');

my $t = 1800000000000;
subs::guide_turn_open({ surface => 'act', path => 'model',
	topic => 'budget', window_app => 'budget', timestamp => $t + 10,
	question => 'how much money do i have available',
	answer => 'You hold 100.00, with 80.00 available.',
	action => 'money', verdict => 1 });
subs::guide_turn_open({ surface => 'act', path => 'model',
	topic => 'appointments', window_app => 'clock', timestamp => $t + 9,
	question => 'what is on my calendar today',
	answer => 'Two appointments.', action => 'agenda', verdict => 1 });
# A thumbs-down never teaches its action.
subs::guide_turn_open({ surface => 'act', path => 'model',
	topic => 'budget', timestamp => $t + 8,
	question => 'how much money is in the account',
	answer => 'Nothing.', action => 'find', verdict => 0 });
# A good verdict on a failed outcome is still not a success.
subs::guide_turn_open({ surface => 'act', path => 'model',
	topic => 'budget', timestamp => $t + 7,
	question => 'how much money will i have',
	answer => 'It failed.', action => 'money', verdict => 1, outcome => 'failed' });
# An ask turn has no action to learn from.
subs::guide_turn_open({ surface => 'ask', path => 'model',
	topic => 'budget', timestamp => $t + 6,
	question => 'explain budgeting', answer => 'A budget is a plan.', verdict => 1 });

my $hint = subs::guide_turn_action_hint({ question => 'how much money do i have' });
like($hint, qr/action "money"/, 'a similar rated question names the money action');
unlike($hint, qr/find/, 'a thumbs-down action is not taught');
unlike($hint, qr/You hold 100/, 'the hint never carries the earlier answer');

is(subs::guide_turn_action_hint({ question => 'what is the weather tonight' }), '',
	'a question with no successful neighbour gets no hint');
is(subs::guide_turn_action_hint({ question => 'explain budgeting' }), '',
	'a row with no action cannot teach one');

my $prompt = help::actions_prompt(undef, 0, 'how much money do i have');
like($prompt, qr/action "money"/, 'the Guide prompt carries the learned action');

done_testing();
