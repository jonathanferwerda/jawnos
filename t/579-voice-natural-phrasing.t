# tests-for: lib/JawnOS/Domain/Recall.pm lib/JawnOS/Domain/TravelVoice.pm lib/JawnOS/Domain/MediaVoice.pm lib/JawnOS/Domain/DailyVoice.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Guide.pm
# covers:    A natural-speech paraphrase matrix over the wave-2 voice resolvers
#           (recall, travel, media, daily) and the last-reply repeat. For each
#           intent several phrasings a person actually says - word order,
#           contractions, synonyms, "please", a name in either order - reach the
#           same answer. A phrase that is ambiguous, names no period, or belongs
#           to another resolver still returns undef so the Guide keeps the turn.
#           The declines that matter are pinned across all the new resolvers: a
#           walk distance is not read as a drive, "when did I last see" is not
#           read as a recall shape, "where am I" stays with place, and the
#           weather and shopping turns are not claimed. Fixtures and stubs follow
#           t/572-t/578, so each answer is a real resolver read over fake rows.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Mojo::Collection;
use JawnOSTest;
use Time::Local qw(timelocal);
use Mojo::JSON qw(encode_json);

require './perl/help.pl';
require 'JawnOS/Domain/VoiceFunnel.pm';
# Load Guide before guide_resolve_target is stubbed: the near-name reconciler in
# the resolvers below reaches Guide through the loader and would otherwise
# replace the local stub with the real definition.
require 'JawnOS/Domain/Guide.pm';
require 'JawnOS/Domain/Recall.pm';
require 'JawnOS/Domain/TravelVoice.pm';
require 'JawnOS/Domain/MediaVoice.pm';
require 'JawnOS/Domain/DailyVoice.pm';
require 'JawnOS/Domain/Ai.pm';

{ package FakeQuery; sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} || [] }) } }

# A fixed clock: Tuesday, December 2 2025 at 15:00 UTC. The suite pins TZ=UTC.
my $now      = timelocal(0, 0, 15, 2, 11, 125) * 1000;
my $last_tue = timelocal(0, 0, 15, 25, 10, 125) * 1000;
my $yday_3pm = timelocal(0, 0, 15, 1, 11, 125) * 1000;

# The real geodesic the Manager helper wraps, without booting Part27.
sub Manager::help_distance_km {
	my ($lat1, $lon1, $lat2, $lon2) = @_;
	return 0 unless defined $lat1 && defined $lon1 && defined $lat2 && defined $lon2;
	return &subs::geodesic_offset($lat1, $lon1, $lat2, $lon2)->{'metres'} / 1000;
}

# ---- shared stubs ----------------------------------------------------------
local *subs::rightNow = sub { $now };
# These phrase fixtures are pinned to UTC; the house-zone day boundary is
# covered by t/601-day-boundary-zone.t. Load Clock first so its own definition
# cannot replace this stub when the loader reaches it.
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };
local *Manager::help_app_visible = sub {
	my $app = $_[0] // '';
	return $app eq 'hidden_app' || $app eq 'hidden_place' || $app eq 'hidden_album' ? 0 : 1;
};
local *subs::appointment_private_now = sub { 0 };
local *subs::private_reachable_now = sub { 0 };
local *subs::private_revealed = sub { 0 };
local *subs::app_hidden_now = sub { ($_[0] // '') eq 'hidden_album' ? 1 : 0 };
local *subs::app_private_now = sub { 0 };
local *subs::cache_get = sub { undef };
local *Manager::help_search = sub { return { apps => [] } };
local *subs::person_relationships = sub {
	return {
		casey_blake     => { value => 'friend',   rating => 1 },
		dana_lee        => { value => 'friend',   rating => 1 },
		stranger_person => { value => 'stranger', rating => 2 },
	};
};
my %GUIDE_TARGET = (
	programming    => { ok => 1, target => { app => 'programming',  name => 'Programming' } },
	casey          => { ok => 1, target => { app => 'casey_blake',  name => 'Casey Blake' } },
	'casey blake'  => { ok => 1, target => { app => 'casey_blake',  name => 'Casey Blake' } },
	alex         => { ok => 0, reason => 'ambiguous', candidates => [ {}, {} ] },
);
local *subs::guide_resolve_target = sub {
	my ($text, %opts) = @_;
	my $key = lc(defined $text ? $text : '');
	$key =~ s/^\s+|\s+$//g;
	return $GUIDE_TARGET{$key} if $GUIDE_TARGET{$key};
	return { ok => 0, reason => 'none', candidates => [] };
};

# The matrix runner: [phrase, expected mode|kind|undef, speech regexp, check].
sub matrix {
	my ($label, $runner, $cases) = @_;
	foreach my $case ( @{$cases} ) {
		my ($text, $expect, $speech_re, $check) = @{$case};
		my $r = $runner->($text);
		if (!defined $expect) {
			ok(!defined $r, $label . ' declines: "' . $text . '"');
			next;
		}
		ok($r && $r->{'handled'}, $label . ' answers: "' . $text . '"');
		is(($r->{'mode'} // $r->{'kind'}), $expect, $label . ' names ' . $expect . ': "' . $text . '"');
		like($r->{'speech'} // '', $speech_re, $label . ' speech: "' . $text . '"') if defined $speech_re;
		$check->($r) if $check;
	}
}

sub answer_recall { return &subs::voice_recall_answer($_[0], { chip_id => 'device123' }) }
sub answer_travel { return &subs::voice_travel_answer($_[0], { chip_id => 'device123' }) }
sub answer_media  { return &subs::voice_media_answer($_[0], { chip_id => 'device123' }) }
sub answer_daily  { return &subs::voice_daily_answer($_[0], { chip_id => 'device123' }) }

# ============================================================ recall
my @appts;
my @person_apps = qw(casey_blake dana_lee);
local *subs::db_query = sub {
	my ($sql) = @_;
	my $rows = $sql =~ /from\s+people/ ? [ map { { app => $_ } } @person_apps ]
		: $sql =~ /from\s+appointments/ ? [ @appts ]
		: [];
	return bless { rows => $rows }, 'FakeQuery';
};

# ---- what was I doing ------------------------------------------------------
{
	@appts = ( { app => 'programming', type => 'start', timestamp => $yday_3pm - 600000, duration => '-1200000' } );
	matrix('recall/doing', \&answer_recall, [
		[ 'what was i doing at 3pm yesterday', 'doing', qr/Programming/ ],
		[ 'what was i doing yesterday at 3pm', 'doing', qr/Programming/ ],
		[ 'what were we doing at 3:00pm yesterday', 'doing', qr/Programming/ ],
		[ 'what was i doing at 3pm', undef ],
		[ 'what was i doing yesterday', undef ],
	]);
}

# ---- the longest -----------------------------------------------------------
{
	@appts = (
		{ app => 'programming', type => 'stop', timestamp => $now - 2 * 86400000, duration => '-3600000' },
		{ app => 'programming', type => 'stop', timestamp => $now - 86400000,     duration => '-7200000' },
	);
	matrix('recall/longest', \&answer_recall, [
		[ q{what's the longest i've spent programming}, 'longest', qr/2 hours/ ],
		[ 'what is the longest time i have spent programming', 'longest', qr/2 hours/ ],
		[ 'what was the longest time i have spent on programming', 'longest', qr/2 hours/ ],
		[ q{what's the longest i've spent on a submarine}, undef ],
	]);
}

# ---- time spent ------------------------------------------------------------
{
	@appts = ( { app => 'programming', type => 'stop', timestamp => $now - 60000, duration => '-5400000' } );
	matrix('recall/time', \&answer_recall, [
		[ 'how much time did i spend programming this week', 'time', qr/1 hour 30 minutes/ ],
		[ 'how much time did i spend on programming this week', 'time', qr/1 hour 30 minutes/ ],
		[ 'how much time have i spent programming this week', 'time', qr/1 hour 30 minutes/ ],
		[ 'how much time have i been programming this week', 'time', qr/1 hour 30 minutes/ ],
		[ 'how many hours have i been programming this week', 'time', qr/1 hour 30 minutes/ ],
		[ 'how long have i been programming this week', 'time', qr/1 hour 30 minutes/ ],
		[ 'how much programming have i been doing this week', 'time', qr/1 hour 30 minutes/ ],
		[ 'how much time have i been knitting this week', undef ],
		[ 'how much time have i been', undef ],
		[ 'how much time did i spend programming', undef ],
	]);
}

# ---- friends ---------------------------------------------------------------
{
	matrix('recall/friends', \&answer_recall, [
		[ 'who are my friends', 'friends', qr/Casey Blake and Dana Lee/ ],
		[ q{who's my friend}, 'friends', qr/Casey Blake and Dana Lee/ ],
		[ 'who are our friends', 'friends', qr/Casey Blake and Dana Lee/ ],
		[ 'who are my neighbors', undef ],
	]);
}

# ---- seen ------------------------------------------------------------------
{
	my ($begin) = &subs::period_bounds('week', $now - 7 * 86400000);
	@appts = (
		{ app => 'casey_blake', type => 'stop', timestamp => $begin + 3600000, duration => '-600000' },
		{ app => 'dana_lee',    type => 'stop', timestamp => $now - 60000,      duration => '-600000' },
	);
	matrix('recall/seen', \&answer_recall, [
		[ 'who did i see last week', 'seen', qr/Last week you saw Casey Blake/ ],
		[ 'who did we see last week', 'seen', qr/Casey Blake/ ],
		[ 'who did i see last week please', 'seen', qr/Casey Blake/ ],
		[ 'who did i see', undef ],
	]);
}

# ---- unseen ----------------------------------------------------------------
{
	@appts = (
		{ app => 'casey_blake', type => 'stop', timestamp => $now - 60 * 86400000, duration => '-600000' },
		{ app => 'dana_lee',    type => 'stop', timestamp => $now - 2 * 86400000,  duration => '-600000' },
	);
	matrix('recall/unseen', \&answer_recall, [
		[ q{who haven't i seen in a month}, 'unseen', qr/Casey Blake/ ],
		[ q{who haven't we seen in a month}, 'unseen', qr/Casey Blake/ ],
		[ q{who haven't i seen in two weeks}, 'unseen', qr/Casey Blake/ ],
		[ q{who haven't i seen}, undef ],
	]);
}

# ---- last talk -------------------------------------------------------------
{
	@appts = (
		{ app => 'casey_blake', type => 'sms',  timestamp => $now - 3 * 86400000 },
		{ app => 'casey_blake', type => 'stop', subtype => 'phone', timestamp => $now - 86400000 },
	);
	matrix('recall/last_talk', \&answer_recall, [
		[ 'when did i last talk to casey', 'last_talk', qr/^You last talked to Casey Blake on / ],
		[ 'when did i last speak with casey', 'last_talk', qr/Casey Blake/ ],
		[ 'when did i last text casey', 'last_talk', qr/Casey Blake/ ],
		[ 'when did i last talk to alex', undef ],
	]);
}

# ---- most time -------------------------------------------------------------
{
	@appts = (
		{ app => 'casey_blake', type => 'stop', timestamp => $now - 60000, duration => '-7200000' },
		{ app => 'dana_lee',    type => 'stop', timestamp => $now - 60000, duration => '-3600000' },
	);
	matrix('recall/most_time', \&answer_recall, [
		[ 'who did i spend the most time with this month', 'most_time', qr/Casey Blake this month, 2 hours/ ],
		[ 'who did we spend the most time with this month', 'most_time', qr/Casey Blake/ ],
		[ 'please tell me who did i spend the most time with this month', 'most_time', qr/Casey Blake/ ],
		[ 'who did i spend the most time with', undef ],
	]);
}

# ============================================================ travel
# ---- where, then -----------------------------------------------------------
{
	my @asked;
	local *Manager::help_where = sub {
		push @asked, $_[0];
		return { found => 1, place => 'Demo City', place_km => '0.045',
			at => 'Tuesday, November 25 2025 at 3:00pm',
			latitude => '42.9700', longitude => '-82.4000' };
	};
	matrix('travel/where', \&answer_travel, [
		[ 'where was i last tuesday at 3pm', 'where', qr/Demo City/,
			sub { is($asked[-1], $last_tue, 'last Tuesday at 3pm names the moment') } ],
		[ 'where did i end up yesterday afternoon', 'where', qr/Demo City/,
			sub { is($asked[-1], $yday_3pm, 'end up reaches yesterday at 3pm') } ],
		[ 'where was i yesterday afternoon', 'where', qr/Demo City/,
			sub { is($asked[-1], $yday_3pm, 'yesterday afternoon is three o\'clock') } ],
		[ 'where was i at 3pm yesterday please', 'where', qr/Demo City/,
			sub { is($asked[-1], $yday_3pm, 'please does not change the moment') } ],
		[ 'where was i yesterday', undef ],
		[ 'where was i at 3pm', undef ],
		[ 'where am i', undef ],
	]);
}

# ---- drive distance --------------------------------------------------------
{
	local *subs::db_query = sub {
		my ($sql, @args) = @_;
		my $rows = [];
		if ($sql =~ /from continent/ && ($args[0] // '') eq 'drive') {
			$rows = [
				{ latitude => '43.0000', longitude => '-75.9400', timestamp => $now - 3600000 },
				{ latitude => '43.0100', longitude => '-75.9400', timestamp => $now - 3540000 },
				{ latitude => '43.0200', longitude => '-75.9400', timestamp => $now - 3480000 },
			];
		}
		return bless { rows => $rows }, 'FakeQuery';
	};
	matrix('travel/drive', \&answer_travel, [
		[ 'how far did i drive today', 'drive', qr/^You drove 2\.2 km today\.$/ ],
		[ 'how many km did i drive this week', 'drive', qr/this week\.$/ ],
		[ 'how far did i drive this month', 'drive', qr/this month\.$/ ],
		[ 'how far did i drive', undef ],
		[ 'how far did i walk today', undef ],
	]);
}

# ---- leaving home ----------------------------------------------------------
{
	my $plate = encode_json({ kind => 'circle', latitude => 43.0, longitude => -75.94, radius_m => 150 });
	local *subs::db_query = sub {
		my ($sql) = @_;
		my $rows = [];
		if ($sql =~ /from settings/) {
			$rows = [ { app => 'home', value => $plate } ];
		}
		elsif ($sql =~ /from continent/) {
			$rows = [
				{ latitude => '43.0000', longitude => '-75.9400', timestamp => $now - 10800000 },
				{ latitude => '43.0100', longitude => '-75.9400', timestamp => $now - 7200000 },
				{ latitude => '43.0000', longitude => '-75.9400', timestamp => $now - 3600000 },
				{ latitude => '43.0200', longitude => '-75.9400', timestamp => $now - 1800000 },
			];
		}
		return bless { rows => $rows }, 'FakeQuery';
	};
	matrix('travel/leave', \&answer_travel, [
		[ 'when did i last leave home', 'leave', qr/^You last left home on /,
			sub { is($_[0]->{'timestamp'}, $now - 1800000, 'the newest crossing is spoken') } ],
		[ 'when did i last leave the house', 'leave', qr/You last left home/ ],
		[ 'when was the last time i left home', 'leave', qr/You last left home/ ],
		[ 'when did i last leave', undef ],
		[ 'when did i last leave work', undef ],
	]);
}

# ---- nearest measured place ------------------------------------------------
{
	local *Manager::help_where = sub {
		return { found => 1, latitude => '43.0000', longitude => '-75.9400' };
	};
	my $demo = encode_json({ kind => 'circle', latitude => 43.0005, longitude => -75.94, radius_m => 50 });
	my $park = encode_json({ kind => 'circle', latitude => 43.0200, longitude => -75.94, radius_m => 50 });
	my $hidden = encode_json({ kind => 'circle', latitude => 43.0, longitude => -75.94, radius_m => 50 });
	local *subs::db_query = sub {
		my ($sql) = @_;
		my $rows = $sql =~ /from settings/
			? [ { app => 'demo_city', value => $demo }, { app => 'test_park', value => $park }, { app => 'hidden_place', value => $hidden } ]
			: [];
		return bless { rows => $rows }, 'FakeQuery';
	};
	matrix('travel/nearest', \&answer_travel, [
		[ q{what's the nearest place i've measured}, 'nearest', qr/Demo City.*metres away/ ],
		[ 'what is the closest place you know', 'nearest', qr/Demo City/ ],
		[ 'which place is closest to me', 'nearest', qr/Demo City/ ],
		[ 'what is the closest town', undef ],
	]);
}

# ---- place to place --------------------------------------------------------
{
	local *Manager::help_where = sub {
		return { found => 1, latitude => '43.0000', longitude => '-75.9400' };
	};
	my $home  = encode_json({ kind => 'circle', latitude => 43.0,  longitude => -75.94, radius_m => 150 });
	my $trail = encode_json({ kind => 'circle', latitude => 43.05, longitude => -75.94, radius_m => 100 });
	local *subs::db_query = sub {
		my ($sql) = @_;
		my $rows = $sql =~ /from settings/
			? [ { app => 'home', value => $home }, { app => 'river_trail', value => $trail } ]
			: [];
		return bless { rows => $rows }, 'FakeQuery';
	};
	matrix('travel/distance', \&answer_travel, [
		[ 'how far is the river trail from home', 'distance', qr/^River Trail is about 5\.6 km from home\.$/ ],
		[ 'how far is it to the river trail', 'distance', qr/from where you are/ ],
		[ 'how far is home from the river trail', 'distance', qr/^Home is about 5\.6 km from River Trail\.$/ ],
		[ 'how far is the submarine from home', undef ],
	]);
}

# ============================================================ media
sub photo_file {
	my @paths = @_;
	return encode_json([ map { { f => $_, uuid => 'f' . $_, type => 'image' } } @paths ]);
}
sub video_file {
	my @paths = @_;
	return encode_json([ map { { f => $_, uuid => 'f' . $_, type => 'video' } } @paths ]);
}

# ---- the count -------------------------------------------------------------
{
	my @rows = (
		{ app => 'cottage',      type => 'image', file => photo_file('/pics/cottage/1.jpg', '/pics/cottage/2.jpg'), timestamp => '100', uuid => 'a' },
		{ app => 'lake_house',   type => 'image', file => photo_file('/pics/lake_house/1.png', '/pics/lake_house/2.png', '/pics/lake_house/3.png'), timestamp => '200', uuid => 'b' },
		{ app => 'hidden_album', type => 'image', file => photo_file('/pics/hidden/1.jpg'), timestamp => '300', uuid => 'c' },
		{ app => 'home_videos',  type => 'video', file => video_file('/vids/home/1.mp4'), timestamp => '400', uuid => 'd' },
	);
	local *subs::db_query = sub {
		my ($sql, @args) = @_;
		my $type = $args[0] // '';
		my @out = grep { ($_->{'type'} // '') eq $type } @rows;
		return bless { rows => \@out }, 'FakeQuery';
	};
	matrix('media/count', \&answer_media, [
		[ 'how many photos do i have', 'count', qr/^You have 5 photos\.$/ ],
		[ 'how many pictures from the cottage', 'count', qr/^You have 2 photos from Cottage\.$/ ],
		[ 'how many photos do i have from the cottage', 'count', qr/2 photos from Cottage/ ],
		[ 'how many videos do i have', 'count', qr/^You have 1 video\.$/ ],
		[ 'how many photos do i have please', 'count', qr/5 photos/ ],
		[ 'how many photos and videos do i have', undef ],
		[ 'how many appointments do i have', undef ],
	]);
}

# ---- the last drawing ------------------------------------------------------
{
	local *Manager::marker_sessions = sub {
		return [
			{ uuid => 'session-new', name => 'Sunset', app => 'marker', layers => 3, server_time => '300' },
			{ uuid => 'session-old', name => 'Older', app => 'marker', layers => 1, server_time => '100' },
		];
	};
	matrix('media/drawing', \&answer_media, [
		[ 'open my last drawing', 'drawing', qr/^Your last drawing is Sunset\.$/ ],
		[ 'show me the last thing i drew', 'drawing', qr/Sunset/ ],
		[ 'show me my latest sketch', 'drawing', qr/Sunset/ ],
		[ 'open the drawing i made last', 'drawing', qr/Sunset/ ],
		[ 'open my last photo', undef ],
		[ 'show me the last drawer', undef ],
	]);
}

{
	local *Manager::marker_sessions = sub { return [] };
	ok(!defined answer_media('open my last drawing'), 'no saved drawing falls through');
}

# ============================================================ daily
# ---- world clock -----------------------------------------------------------
{
	local *subs::clock_zone_valid = sub {
		my ($zone) = @_;
		return (defined $zone && $zone =~ m{^(?:Asia|Europe|America|Australia|Pacific|Atlantic|Africa)/}) ? 1 : 0;
	};
	local *subs::clock_zone_text = sub {
		my ($ms, $zone, $format) = @_;
		return '08:15am' if defined $format && $format eq '%I:%M%P';
		return '2027-01-15';
	};
	matrix('daily/world_clock', \&answer_daily, [
		[ 'what time is it in tokyo', 'world_clock', qr/8:15am in Tokyo/ ],
		[ q{what's the time in london}, 'world_clock', qr/in London/ ],
		[ 'tell me the time in new york', 'world_clock', qr/in New York/ ],
		[ 'what time is it in tokyo please', 'world_clock', qr/in Tokyo/ ],
		[ 'what time is it in atlantis', undef ],
		[ 'what time is it', undef ],
	]);
}

# ---- add a friend ----------------------------------------------------------
{
	my @calls;
	local *subs::controller_builder = sub { return bless {}, 'FakeController' };
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		push @calls, { action => $action, opts => $opts };
		return { ok => 0, confirm => 1, staged => 'friend-1',
			speech => 'I can make that person a friend. Say yes to confirm.' };
	};
	matrix('daily/friend', \&answer_daily, [
		[ 'add casey as a friend', 'friend', qr/Say yes to confirm/,
			sub { is($_[0] && $calls[-1]->{'action'}->{'params'}->{'app'}, 'casey_blake', 'the person reaches the write') } ],
		[ 'make casey my friend', 'friend', qr/Say yes to confirm/ ],
		[ 'casey is my friend', 'friend', qr/Say yes to confirm/ ],
	]);
	@calls = ();
	ok(!defined answer_daily('add alex as a friend'), 'an ambiguous name is left to the Guide');
	is(scalar @calls, 0, 'an ambiguous name does not reach the write');
}

# ---- pay a bill ------------------------------------------------------------
{
	my @calls;
	local *subs::controller_builder = sub { return bless {}, 'FakeController' };
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		push @calls, { action => $action, opts => $opts };
		return { ok => 0, confirm => 1, staged => 'pay-1',
			speech => 'I can pay that bill. Say yes to confirm.' };
	};
	matrix('daily/pay', \&answer_daily, [
		[ 'pay the hydro bill', 'pay', qr/Say yes to confirm/,
			sub { is($calls[-1]->{'action'}->{'params'}->{'vendor'}, 'hydro', 'the vendor reaches the write') } ],
		[ 'please pay the electric bill', 'pay', qr/Say yes to confirm/,
			sub { is($calls[-1]->{'action'}->{'params'}->{'vendor'}, 'electric', 'please is ignored') } ],
		[ 'pay rent', 'pay', qr/Say yes to confirm/,
			sub { is($calls[-1]->{'action'}->{'params'}->{'vendor'}, 'rent', 'a bare vendor is read') } ],
		[ 'pay', undef ],
	]);

	local *Manager::app_action_execute = sub { return { ok => 0, error => 'I could not find an open Hydro bill.' } };
	ok(!defined answer_daily('pay the hydro bill'), 'a vendor with no open bill is left to the Guide');
}

# ---- shop purchases --------------------------------------------------------
{
	my @calls;
	local *subs::controller_builder = sub { return bless {}, 'FakeController' };
	local *Manager::app_action_execute = sub {
		my ($c, $action, $opts) = @_;
		push @calls, { action => $action, opts => $opts };
		return { ok => 1, speech => 'You spent 42.50 at Costco last month: milk, eggs.',
			data => { vendor => 'Costco', period => 'last month', count => 2, total => 42.5, items => [ 'milk', 'eggs' ] } };
	};
	matrix('daily/purchases', \&answer_daily, [
		[ 'what did i buy at costco last month', 'purchases', qr/42\.50/,
			sub { is($calls[-1]->{'action'}->{'params'}->{'period'}, 'last_month', 'last month is passed') } ],
		[ 'what did i get from costco yesterday', 'purchases', qr/42\.50/,
			sub { is($calls[-1]->{'action'}->{'params'}->{'period'}, 'yesterday', 'yesterday is passed') } ],
		[ 'what did i buy at costco this week', 'purchases', qr/42\.50/,
			sub { is($calls[-1]->{'action'}->{'params'}->{'period'}, 'week', 'this week is passed') } ],
	]);

	local *Manager::app_action_execute = sub {
		return { ok => 1, speech => 'I have no purchases at Costco last month.',
			data => { vendor => 'Costco', period => 'last month', count => 0, total => 0, items => [] } };
	};
	ok(!defined answer_daily('what did i buy at costco last month'), 'a period with no rows is left to the Guide');
}

# ---- read that again (the repeat lives in Ai.pm) ---------------------------
{
	for my $text ( 'read that again', 'say that again', 'repeat that', 'what did you say' ) {
		ok(&subs::voice_repeat_requested($text), '"' . $text . '" asks for the last reply again');
	}
	for my $text ( 'read my last email', 'what did i say', 'add milk to the shopping list' ) {
		ok(!&subs::voice_repeat_requested($text), '"' . $text . '" is not a repeat request');
	}
}

# ============================================================ declines that must not be stolen
{
	local *subs::db_query = sub {
		my ($sql) = @_;
		my $rows = $sql =~ /from\s+people/ ? [ map { { app => $_ } } @person_apps ]
			: $sql =~ /from\s+appointments/ ? [
				{ app => 'casey_blake', type => 'stop', subtype => 'phone', timestamp => $now - 86400000 },
			] : [];
		return bless { rows => $rows }, 'FakeQuery';
	};
	local *Manager::help_where = sub {
		return { found => 1, place => 'Demo City', place_km => '0.045',
			at => 'Tuesday, December 02 2025 at 3:00pm',
			latitude => '42.9700', longitude => '-82.4000' };
	};

	# "how far did I walk today" is not a drive; travel must leave it.
	ok(!defined answer_travel('how far did i walk today'), 'walk distance is not a drive');
	ok(!defined answer_recall('how far did i walk today'), 'walk distance is not a recall shape');

	# "when did I last see" belongs to history; recall must not claim it.
	ok(!defined answer_recall('when did i last see casey'), 'when did i last see stays with history');
	ok(!defined answer_travel('when did i last see casey'), 'when did i last see is not a departure');

	# "where am I" belongs to place; travel's named moment must decline it.
	ok(!defined answer_travel('where am i'), 'where am i stays with place');
	my $place = &subs::voice_funnel_place_answer('where am i', { chip_id => 'device123' });
	ok($place && $place->{'handled'}, 'the place resolver keeps where am i');

	# The weather and shopping turns are nobody's fast answer here.
	for my $text ( "what's the weather tomorrow", 'add milk to the shopping list' ) {
		ok(!defined answer_recall($text), '"' . $text . '" is not a recall shape');
		ok(!defined answer_travel($text), '"' . $text . '" is not a travel shape');
		ok(!defined answer_media($text), '"' . $text . '" is not a media shape');
		ok(!defined answer_daily($text), '"' . $text . '" is not a daily shape');
	}
}

done_testing();
