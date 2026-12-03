# tests-for: lib/JawnOS/Domain/Recall.pm
# covers:    the session-aware duration in the recall analytics. A completed
#           session is a `stop` row and counts its measured span; a still-open
#           session is a `start` row whose stored duration is the length it was
#           planned for, not the time it has run, so it counts from its
#           timestamp to now; a start a later stop completes is not counted on
#           top of that stop; and a `record` counts its duration. The
#           time-spent, longest and most-time reads share one helper.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use Mojolicious;
use Mojo::Collection;
use Time::Local qw(timelocal timegm);

require './perl/help.pl';
require 'JawnOS/Domain/VoiceFunnel.pm';
require 'JawnOS/Domain/Recall.pm';

{ package FakeQuery; sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} }) } }

# A fixed clock: Tuesday, December 2 2025 at 15:00 local.
my $now = timelocal(0, 0, 15, 2, 11, 125) * 1000;

my @appts;
my @person_apps = qw(brian_blake dana_lee);

local *subs::db_query = sub {
	my ($sql, @args) = @_;
	my $rows = $sql =~ /from\s+people/ ? [ map { { app => $_ } } @person_apps ]
		: $sql =~ /from\s+appointments/ ? [ @appts ]
		: [];
	return bless { rows => $rows }, 'FakeQuery';
};
local *Manager::help_app_visible = sub { 1 };
local *subs::appointment_private_now = sub { 0 };
local *subs::private_reachable_now = sub { 0 };
local *subs::private_revealed = sub { 0 };
local *subs::rightNow = sub { $now };
local *subs::guide_resolve_target = sub {
	my ($text, %opts) = @_;
	my $key = lc($text // '');
	$key =~ s/^\s+|\s+$//g;
	my %app = (programming => 'programming');
	my %person = (brian => 'brian_blake');
	my %map = (($opts{'kind'} // '') eq 'person') ? %person : %app;
	return { ok => 1, target => { app => $map{$key}, name => ucfirst($key) } } if $map{$key};
	return { ok => 0, reason => 'none', candidates => [] };
};

# The calendar period_bounds reads: a day and a month.
local *subs::period_bounds = sub {
	my ($unit, $ts) = @_;
	my @lt = localtime($ts / 1000);
	if ($unit eq 'day') {
		my $begin = timelocal(0, 0, 0, $lt[3], $lt[4], $lt[5]) * 1000;
		return ($begin, $begin + 86400000, 0);
	}
	if ($unit eq 'week') {
		my $back = $lt[6] % 7;
		my $opens = timegm(0, 0, 0, $lt[3], $lt[4], $lt[5]) - $back * 86400;
		my @d = gmtime($opens);
		my $begin = timelocal(0, 0, 0, $d[3], $d[4], $d[5]) * 1000;
		return ($begin, $begin + 7 * 86400000, 0);
	}
	if ($unit eq 'month') {
		my $index = ($lt[5] + 1900) * 12 + $lt[4];
		my $begin = timelocal(0, 0, 0, 1, $index % 12, int($index / 12)) * 1000;
		my $next = $index + 1;
		my $end = timelocal(0, 0, 0, 1, $next % 12, int($next / 12)) * 1000;
		return ($begin, $end, 0);
	}
	return ();
};

sub answer {
	my ($text) = @_;
	return &subs::voice_recall_answer($text, { chip_id => 'device123' });
}

# ------------------------------------------------------------ running start + stops
# The reported shape: two completed sessions and one still running. The start
# row stores the length the session was planned for (-3568000, 59m28s), not the
# ~20 minutes it had actually run; reading it made the answer 2h47m53s.
{
	my $running_at = $now - 20 * 60000;
	@appts = (
		{ app => 'programming', type => 'stop',  timestamp => $now - 4 * 3600000, duration => '-3554785' },
		{ app => 'programming', type => 'stop',  timestamp => $now - 2 * 3600000, duration => '-2950607' },
		{ app => 'programming', type => 'start', timestamp => $running_at,        duration => '-3568000' },
	);
	my $r = answer('how long have i spent programming today');
	ok($r && $r->{'handled'}, 'the time-spent question answers');
	is($r->{'mode'}, 'time', 'the answer names the time mode');
	is($r->{'seconds'}, 7705,
		'two stops plus the 20-minute-running start, not the start planned duration');
	isnt($r->{'seconds'}, 10073, 'the start stored duration is not summed');
	is($r->{'speech'}, 'You spent 2 hours 8 minutes 25 seconds on Programming today.',
		'and the speech reads the corrected total');
}

# ------------------------------------------------------------ a stopped session
{
	@appts = ( { app => 'programming', type => 'stop', timestamp => $now - 60000, duration => '-3600000' } );
	my $r = answer('how long have i spent programming today');
	ok($r && $r->{'handled'}, 'a single stopped session answers');
	is($r->{'seconds'}, 3600, 'a stopped session counts its stop measured span');
	is($r->{'speech'}, 'You spent 1 hour on Programming today.', 'and the speech reads one hour');
}

# ------------------------------------------------------------ a record
{
	@appts = ( { app => 'programming', type => 'record', timestamp => $now - 60000, duration => '-1800000' } );
	my $r = answer('how long have i spent programming today');
	ok($r && $r->{'handled'}, 'a record answers');
	is($r->{'seconds'}, 1800, 'a record counts its duration');
	is($r->{'speech'}, 'You spent 30 minutes on Programming today.', 'and the speech reads half an hour');
}

# ------------------------------------------------------------ start covered by its stop
{
	# A start whose planned length was two hours, closed by its measured stop of
	# thirty minutes: the pair is one session and counts once.
	@appts = (
		{ app => 'programming', type => 'start', timestamp => $now - 3600000, duration => '-7200000' },
		{ app => 'programming', type => 'stop',  timestamp => $now - 1800000, duration => '-1800000' },
	);
	my $r = answer('how long have i spent programming today');
	ok($r && $r->{'handled'}, 'a start and its following stop answer');
	is($r->{'seconds'}, 1800, 'only the stop measured span counts, not the start planned duration');
}

# ------------------------------------------------------------ longest reads the fix
{
	# The running start's planned two hours is longer than the completed hour, but
	# only the ~20 minutes it has run is real; the completed stop remains longest.
	@appts = (
		{ app => 'programming', type => 'stop',  timestamp => $now - 7200000, duration => '-3600000' },
		{ app => 'programming', type => 'start', timestamp => $now - 1200000, duration => '-7200000' },
	);
	my $r = answer(q{what's the longest i've spent programming});
	ok($r && $r->{'handled'}, 'the longest question answers');
	is($r->{'seconds'}, 3600, 'the completed hour beats the running start, which stores a planned two hours');
	like($r->{'speech'}, qr/longest you have spent on Programming was 1 hour/, 'and the speech names one hour');
}

# ------------------------------------------------------------ most time reads the fix
{
	# Dana's running start plans two hours but has only run ~20 minutes; Brian's
	# completed hour is the real largest sum.
	@appts = (
		{ app => 'brian_blake', type => 'stop',  timestamp => $now - 3600000, duration => '-3600000' },
		{ app => 'dana_lee',    type => 'start', timestamp => $now - 1200000, duration => '-7200000' },
	);
	my $r = answer('who did i spend the most time with this month');
	ok($r && $r->{'handled'}, 'the most-time question answers');
	is($r->{'seconds'}, 3600, 'the completed hour beats the running start planned two hours');
	like($r->{'speech'}, qr/^You spent the most time with Brian Blake this month, 1 hour\.$/,
		'and the speech names the person with the real largest sum');
}

done_testing();
