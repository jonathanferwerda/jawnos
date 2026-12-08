# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Manager/Part01.pm
# covers:    The Guide's time resolver reads weekday phrases ("next tuesday at
#           3pm", "monday") locally in the house zone, and when it still cannot
#           read a phrase it asks the time machine's own resolver (the interface
#           behind /manager/ago) in TIME-ONLY mode, so a phrase can never write an
#           appointment. The full time machine keeps its create half; the mode is
#           part of the model cache key so the two answers never cross.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require JawnOS::Domain::Loader;
subs::preload($_) for qw(
	guide_resolve_when resolve_when rightNow clock_zone_house clock_zone_adopt clock_zone_text
);

my $now = 1_800_000_000_000;   # 2027-01-15 08:00 UTC, a Friday

# ------------------------------------------------------------ the local weekday reader
{
	no warnings 'redefine';
	local *subs::rightNow = sub { $now };
	local *subs::clock_zone_house = sub { 'America/New_York' };

	my $ts = subs::guide_resolve_when('next tuesday at 3pm');
	is(subs::clock_zone_text($ts, 'America/New_York', '%A %Y-%m-%d %H:%M'),
		'Tuesday 2027-01-19 15:00',
		'next tuesday at 3pm lands on the next Tuesday at 15:00 in the house zone');

	my $monday = subs::guide_resolve_when('monday');
	is(subs::clock_zone_text($monday, 'America/New_York', '%A %Y-%m-%d'),
		'Monday 2027-01-18', 'a bare weekday lands on its next occurrence');
	is(subs::clock_zone_text($monday, 'America/New_York', '%H:%M'),
		subs::clock_zone_text($now, 'America/New_York', '%H:%M'),
		'and keeps the present time of day');

	# The same weekday as today, named with no hour, is next week rather than now.
	my $friday = subs::guide_resolve_when('friday');
	is(subs::clock_zone_text($friday, 'America/New_York', '%A %Y-%m-%d'),
		'Friday 2027-01-22', 'a same-day weekday with no hour is next week');
	ok($friday > $now, 'and stays ahead of now');

	# the existing relative reader already covers days and weeks
	is(subs::guide_resolve_when('in 3 days'), $now + 3 * 86400000,
		'in N days is still a relative length');
}

# ------------------------------------------------------------ the time-only fallback
{
	no warnings 'redefine';
	my @calls;
	my $stub = 1_700_000_000_000;
	local *subs::rightNow = sub { $now };
	local *subs::clock_zone_house = sub { 'America/New_York' };
	local *Manager::time_machine_read = sub {
		my ($spec, $ts, $deep, $time_only) = @_;
		push @calls, { spec => $spec, ts => $ts, deep => $deep, time_only => $time_only };
		return $stub;
	};

	my $got = subs::guide_resolve_when('the day the Berlin Wall fell');
	is($got, $stub, 'an unreadable phrase takes the time machine\'s moment');
	is(scalar @calls, 1, 'the resolver is called once');
	is($calls[0]{'spec'}, 'the day the Berlin Wall fell', 'with the spoken phrase');
	is($calls[0]{'ts'}, $now, 'anchored at now');
	is($calls[0]{'deep'}, 1, 'as a deep read');
	is($calls[0]{'time_only'}, 1, 'and time-only, so it can never create anything');

	# a common phrase keeps the local answer and never reaches the fallback
	@calls = ();
	subs::guide_resolve_when('next tuesday at 3pm');
	subs::guide_resolve_when('tomorrow at 9am');
	subs::guide_resolve_when('in 20 minutes');
	is(scalar @calls, 0, 'the common phrases are read locally, not by the fallback');

	# an unreadable fallback leaves the moment at now
	local *Manager::time_machine_read = sub { return undef };
	is(subs::guide_resolve_when('the day the Berlin Wall fell'), $now,
		'an unreadable fallback keeps now');
}

# ------------------------------------------------------------ time-only creates nothing
require 'JawnOS/Manager/Part01.pm';

{
	no warnings 'redefine';
	my (@writes, @staged, @prompts);
	local *subs::rightNow = sub { $now };
	local *subs::clock_zone_house = sub { 'America/New_York' };
	local $Manager::config = {};
	local *Manager::guide_time_keywords = sub { return () };
	local *Manager::help_search = sub { return {} };
	local *Manager::help_search_summary = sub { return '' };
	local *Manager::guide_when_ms = sub { return $now + 3600000 };
	local *Manager::appointment_writer = sub { push @writes, [@_] };
	local *Manager::guide_stage_appointment = sub { push @staged, [@_] };
	local *subs::setting_grabber = sub {
		my ($q) = @_;
		return 'test-model' if ref $q eq 'HASH' && ($q->{'setting'} // '') eq 'help_assistant';
		return 'on';
	};
	local *subs::ai_role_thinking_effective = sub { return 'off' };
	local *subs::json_from_model = sub {
		my ($text) = @_;
		require JSON::PP;
		return JSON::PP::decode_json($text);
	};
	my $reply = '{"action":"create","app":"lunch","title":"Lunch","when":"tomorrow at noon"}';
	local *subs::evaluation_model_call_role = sub {
		push @prompts, $_[1];
		return ($reply, undef);
	};

	my $only = Manager::guide_time_machine('start lunch tomorrow at noon', $now, 1);
	ok(!defined $only, 'a create answer in time-only mode yields no moment');
	is(scalar @writes, 0, 'and writes no appointment');
	is(scalar @staged, 0, 'and stages none either');
	like($prompts[-1] // '', qr/Do not create/i,
		'the time-only prompt tells the model not to create');
	unlike($prompts[-1] // '', qr/"action":"create"/,
		'and never offers the create action');

	# the full mode (the time machine UI) still creates exactly one appointment
	@prompts = ();
	my $full = Manager::guide_time_machine('start lunch tomorrow at noon', $now, 0);
	is($full, $now + 3600000, 'the full mode still reads the created moment');
	is(scalar(@writes) + scalar(@staged), 1,
		'and creates exactly one appointment');
}

done_testing();
