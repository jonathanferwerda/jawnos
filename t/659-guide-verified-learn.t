# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm
# covers:    A verified action outcome (outcome = 'verified') is a successful
#           Guide turn with no thumbs-up: guide_turn_recent({ successful => 1 })
#           keeps it, guide_turn_lessons learns its answer, guide_turn_action_hint
#           names its action and guide_rule_candidates counts it as good. An
#           unverified outcome, a verified turn with a thumbs-down, and a
#           failed/undone outcome are never successful, so the privacy and
#           loss rules stay as they were.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/help.pl';

# The domain layer is lazy: load the real definitions before calling them.
subs::preload($_) for qw(
	guide_turn_open guide_turn_recent guide_turn_lessons
	guide_turn_action_hint guide_rule_candidates update_database
);
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-verified-learn-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::setting_deleter({ app => '__president', setting => 'guide_rules' });

my $t = 1800000000000;
sub add_turn {
	my (%over) = @_;
	return subs::guide_turn_open({
		surface => 'act', path => 'model', timestamp => $t,
		%over,
	});
}
sub successful_questions {
	my $rows = subs::guide_turn_recent({ successful => 1, limit => 200 });
	return map { defined $_->{'question'} ? "$_->{'question'}" : '' } @{ $rows || [] };
}

# ------------------------------------------------------------ the successful set
# A verified write with no verdict is a success on its own.
add_turn(topic => 'music', window_app => 'music', timestamp => $t + 10,
	question => 'play the evening jazz mix', action => 'play_music',
	answer => 'The Evening Jazz mix is playing.', outcome => 'verified');
# An unverified outcome is not a success, even with no thumbs-down.
add_turn(topic => 'music', window_app => 'music', timestamp => $t + 9,
	question => 'skip to the next episode', action => 'media_next',
	answer => 'I skipped the episode.', outcome => 'unverified');
# A thumbs-down always wins over a verified outcome.
add_turn(topic => 'music', window_app => 'music', timestamp => $t + 8,
	question => 'play the dinner jazz mix', action => 'play_music',
	answer => 'The dinner mix played.', outcome => 'verified', verdict => 0);
# A failed outcome loses even when the browser called it a success.
add_turn(topic => 'music', window_app => 'music', timestamp => $t + 7,
	question => 'play the broken jazz mix', action => 'play_music',
	answer => 'That did not play.', outcome => 'failed', action_ok => 1);

my @success = successful_questions();
ok((grep { $_ eq 'play the evening jazz mix' } @success),
	'a verified outcome is in the successful set without a verdict');
ok(!(grep { $_ eq 'skip to the next episode' } @success),
	'an unverified outcome is not successful');
ok(!(grep { $_ eq 'play the dinner jazz mix' } @success),
	'a verified outcome with a thumbs-down is not successful');
ok(!(grep { $_ eq 'play the broken jazz mix' } @success),
	'a failed outcome is not successful');

# The rest of the loop reads the same successful set: lessons, the action hint.
my $lessons = subs::guide_turn_lessons({ topic => 'music' });
like($lessons, qr/The Evening Jazz mix is playing\./,
	'a verified turn teaches its answer as a lesson');
unlike($lessons, qr/I skipped the episode\./,
	'an unverified turn never reaches the lessons block');
unlike($lessons, qr/The dinner mix played\./,
	'a verified thumbs-down turn never reaches the lessons block');
like(subs::guide_turn_action_hint({ question => 'play the evening jazz mix' }),
	qr/action "play_music"/, 'a verified turn teaches its action');

# ------------------------------------------------------------ the rule candidates
# Two verified turns of one shape are a good group; a verified thumbs-down of
# the same shape is bad evidence in that group and never good.
subs::db_query('delete from guide_turn');
for my $i (1 .. 2) {
	add_turn(topic => 'music', timestamp => $t + 30 - $i,
		question => 'play the evening jazz mix', action => 'play_music',
		answer => 'The Evening Jazz mix is playing.', outcome => 'verified');
}
add_turn(topic => 'music', timestamp => $t + 20,
	question => 'play the evening jazz mix', action => 'play_music',
	answer => 'That mix failed.', outcome => 'verified', verdict => 0);

my $cand = subs::guide_rule_candidates();
is(ref $cand, 'ARRAY', 'the candidates are an arrayref');
my ($group) = grep {
	($_->{'app'} // '') eq 'music'
		&& join(' ', @{ $_->{'match'} // [] }) =~ /play evening jazz mix/
} @{ $cand || [] };
ok($group, 'a repeated verified pattern becomes a candidate');
is($group->{'good'}, 2, 'the verified turns count as good');
is($group->{'bad'}, 1, 'the verified thumbs-down counts as bad, not good');
like($group->{'rule'}, qr/steps that worked/,
	'a group with more good than bad suggests the working steps');

done_testing();
