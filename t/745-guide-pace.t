# tests-for: lib/JawnOS/Domain/Recall.pm lib/JawnOS/Domain/Appointment2.pm
# covers:    The pace answer: "how much programming am I on pace to do this
#           week" reads the same appointment statistics the window's Time view
#           shows and speaks the rate carried to the period's end. The Guide tool
#           maps mode=pace onto the same words, and a finished period or a
#           period with no rate falls back to what has been done.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

require 'JawnOS/Domain/Recall.pm';

my $now = 1764000000000;

{
	local *subs::rightNow = sub { return $now };
	local *subs::clock_zone_house = sub { return 'UTC' };
	local *subs::clock_zone_adopt = sub { return sub { } };
	local *subs::_recall_resolve_app = sub {
		my ($entity) = @_;
		$entity = '' unless defined $entity;
		return lc($entity) eq 'programming' ? 'programming' : '';
	};
	local *subs::_recall_app_visible = sub { return 1 };
	local *subs::_recall_app_name = sub { return 'Programming' };
	local *subs::appointment_statistics_for = sub {
		my ($app, $when) = @_;
		return {
			item => $app,
			periods => [
				{ key => 'today', label => 'Today', duration => 3600000,
				  projected => { duration => 7200000, count => 2, money => 10, percent => 50 } },
				{ key => 'week', label => 'This week', duration => 9660000,
				  projected => { duration => 19332000, count => 4, money => 20, percent => 50 } },
				{ key => 'month', label => 'This month', duration => 0, projected => undef },
				{ key => 'year', label => 'This year', duration => 0, projected => undef },
			],
		};
	};

	my $week = &subs::voice_recall_answer('how much programming am I on pace to do this week?');
	ok(ref $week eq 'HASH', 'the pace question is answered');
	is($week->{'mode'}, 'pace', 'the answer names the pace mode');
	is($week->{'app'}, 'programming', 'and the app it read');
	like($week->{'speech'}, qr/on pace for 5 hours 22 minutes/, 'it speaks the projected time');
	like($week->{'speech'}, qr/have done 2 hours 41 minutes/, 'and what has been done so far');
	is($week->{'projected_seconds'}, 19332, 'the machine form carries the projection');

	# A period with no rate carries the total instead.
	my $month = &subs::voice_recall_answer('what is my programming pace this month');
	ok(ref $month eq 'HASH', 'a month with no rate is still answered');
	like($month->{'speech'}, qr/too early to carry a pace/, 'and says the pace is not ready');

	# The tool's structured arguments reach the same words.
	my $via_tool = &subs::voice_recall_action(
		{ mode => 'pace', app => 'programming', period => 'this week' });
	ok(ref $via_tool eq 'HASH', 'mode=pace runs the same answer');
	is($via_tool->{'mode'}, 'pace', 'and keeps the pace mode');

	# A question with no app, or a period outside the four, is left to the model.
	my $no_app = &subs::voice_recall_answer('am I on pace this week?');
	is($no_app, undef, 'a pace question with no app is not answered here');
	my $last_week = &subs::voice_recall_answer('how much programming am I on pace to do last week?');
	is($last_week, undef, 'a finished period is not a carried pace');
}

done_testing();
