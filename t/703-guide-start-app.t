# tests-for: perl/help.pl lib/JawnOS/Manager/Part01.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Controller/manager_help.pm
# covers:    Starting a named appointment app. start_intent_plan turns "start
#           sausages" into the Guide's create with type start (the session the
#           appointment log records) instead of a capability search; "start a
#           timer" is the Clock's own timer start and "start music" is the
#           player's transport play, while "start a game" and an unknown object
#           stay with the model. The capabilities search no longer scores on the
#           action verb: help::capabilities_query_plan drops "start"/"open"/... so
#           "start sausages cooking" returns a short miss, never the start-shaped
#           catalogue, while "start a timer" still finds the Clock and a plain
#           "what can you do" still lists. The guide-answer cache key is versioned
#           so the pre-fix "start sausages" dump can never answer the corrected
#           turn, and the prompt hands capabilities the person's object words.
#           The delayed start reads "I want to take a walk in a minute" as that
#           walk staged for the moment (delayed_intent_plan), a bare "I want to
#           take a walk" asks Now, or in a minute? and holds the answers, and
#           delayed_intent_answer completes the held start from "now" or a span.
#           A clock time is read on the house clock: one already behind today
#           rolls to tomorrow, one still ahead keeps today, and a span is never
#           rolled. The looser spans ("in half an hour", "in an hour and a
#           half", "in a couple of hours", "in a few minutes") and a meal
#           ("after dinner", "at dinner", "around dinner time") resolve to the
#           moments they name.
#           guide_when_ms reads the plan's words as the moment the stage route
#           writes. A written date keeps the house time of day: on a UTC box a
#           late-evening phrase (23:57 EST) used to resolve to the small UTC
#           hours of the named date, which is still the evening before in the
#           house zone - so an all-day appointment for that date was floored
#           by day_span to the day before it.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json decode_json);
use Time::Local qw(timegm);
use JawnOSTest;

my $root = JawnOSTest::root();
require JawnOS::Domain::Loader;
require "$root/perl/gb.pl";
require "$root/perl/help.pl";
require 'JawnOS/Manager/Part29.pm';
require 'JawnOS/Manager/Part01.pm';
require "$root/lib/JawnOS/Controller/manager_help.pm";

subs::preload($_) for qw(
	unformat_name format_name setting_grabber setting_setter
	agent_tool_active_bindings rightNow controller_builder
	resolve_when date_leftover number_words_to_digits time_abbrev_translator
	ago_calc usual_ritual_time usual_times_for clock_zone_house clock_zone_text clock_zone_adopt
);

# A small, fixed appointment layer for the intent: "sausages" and "email test"
# are known apps, "music" is a known app too (the music branch must still win).
# The localisations live in this block so they are still in force at every call.
# ------------------------------------------------------------ the start intent
{
	local *subs::appointment_names = sub { { sausages => 1, 'email test' => 1, music => 1 } };
	local *subs::unformat_name = sub {
		my $s = lc($_[0] // '');
		$s =~ s/[^a-z0-9]+/_/g;
		$s =~ s/^_+|_+$//g;
		return $s;
	};
	local *subs::guide_name_normalize = sub {
		my $s = lc($_[0] // '');
		$s =~ s/[^\p{L}\p{N}]+//g;
		return $s;
	};
	local *subs::guide_aka_read = sub { {} };
	local *subs::guide_aliases_read = sub { {} };

is_deeply(
	help::start_intent_plan('start sausages'),
	{ action => 'create', app => 'sausages', type => 'start', final => 1 },
	'"start sausages" stages a start for the appointment app',
);
is_deeply(
	help::start_intent_plan('begin the sausages'),
	{ action => 'create', app => 'sausages', type => 'start', final => 1 },
	'"begin the <app>" is the same start',
);
is_deeply(
	help::start_intent_plan('start sausages cooking'),
	{ action => 'create', app => 'sausages', type => 'start', final => 1 },
	'a trailing activity word still finds the app',
);
is_deeply(
	help::start_intent_plan('start email test'),
	{ action => 'create', app => 'email test', type => 'start', final => 1 },
	'a multi-word app name resolves whole',
);
is_deeply(
	help::start_intent_plan('please start the sausages'),
	{ action => 'create', app => 'sausages', type => 'start', final => 1 },
	'a polite lead-in and article do not change the app',
);

is_deeply(
	help::start_intent_plan('start a timer'),
	{
		action => 'app', app => 'clock', do => 'timer',
		params => { action => 'start' }, final => 1,
	},
	'"start a timer" is the Clock timer, never an appointment create',
);
is_deeply(
	help::start_intent_plan('start music'),
	{
		action => 'app', app => 'music', do => 'transport',
		params => { action => 'play' }, final => 1,
	},
	'"start music" is the player transport, never an appointment create',
);

is(help::start_intent_plan('start a game'), undef,
	'a game keeps its own app action, not an appointment create');
is(help::start_intent_plan('start frobnicate'), undef,
	'an unknown object returns no intent so the model asks');
is(help::start_intent_plan('started sausages'), undef,
	'a past-tense word is not the start verb');
is(help::start_intent_plan('start a 10 minute timer'), undef,
	'a timer with a duration stays with the model so the length is not dropped');

is_deeply(
	help::start_intent_plan('start'),
	{ action => 'say', text => 'What would you like me to start?', final => 1 },
	'a bare "start" asks what to start instead of dumping the catalogue',
);
}

# ----------------------------------------------------- the delayed start
# "I want to take a walk in a minute" is a walk staged to begin in a minute,
# not a wish: the plan is the same create/start with the moment in `when`. A
# bare activity has no moment yet, so it asks the one question the next line
# finishes and holds the answers as the conversation's pending choice.
{
	local *subs::appointment_names = sub { { walk => 1, driving => 1, sausages => 1, music => 1 } };
	local *subs::unformat_name = sub {
		my $s = lc($_[0] // '');
		$s =~ s/[^a-z0-9]+/_/g;
		$s =~ s/^_+|_+$//g;
		return $s;
	};
	local *subs::guide_name_normalize = sub {
		my $s = lc($_[0] // '');
		$s =~ s/[^\p{L}\p{N}]+//g;
		return $s;
	};
	local *subs::guide_aka_read = sub { {} };
	local *subs::guide_aliases_read = sub { {} };

	is_deeply(
		help::delayed_intent_plan('I want to take a walk in a minute'),
		{
			action => 'create', app => 'walk', type => 'start',
			when => 'in a minute', text => 'Start a walk in a minute?', final => 1,
		},
		'"I want to take a walk in a minute" stages a walk one minute from now',
	);
	is_deeply(
		help::delayed_intent_plan("I'm going to take a walk in a minute"),
		{
			action => 'create', app => 'walk', type => 'start',
			when => 'in a minute', text => 'Start a walk in a minute?', final => 1,
		},
		'"I am going to" is the same delayed start',
	);
	is_deeply(
		help::delayed_intent_plan("I'll walk in 20 minutes"),
		{
			action => 'create', app => 'walk', type => 'start',
			when => 'in 20 minutes', text => 'Start a walk in 20 minutes?', final => 1,
		},
		"a contraction and a number of minutes both read",
	);
	is_deeply(
		help::delayed_intent_plan("let's go for a drive in an hour"),
		{
			action => 'create', app => 'driving', type => 'start',
			when => 'in an hour', text => 'Start a drive in an hour?', final => 1,
		},
		'a drive resolves to the driving session and reads as a drive',
	);
	is_deeply(
		help::delayed_intent_plan('I want to take a walk at 3pm'),
		{
			action => 'create', app => 'walk', type => 'start',
			when => '3pm', text => 'Start a walk at 3pm?', final => 1,
		},
		'an "at <clock>" moment is the staged time, said back with "at"',
	);
	is_deeply(
		help::delayed_intent_plan('I want to take a walk after 20 minutes'),
		{
			action => 'create', app => 'walk', type => 'start',
			when => 'in 20 minutes', text => 'Start a walk in 20 minutes?', final => 1,
		},
		'"after <span>" is the same forward moment',
	);
	is_deeply(
		help::delayed_intent_plan('I want to take a walk at dinner'),
		{
			action => 'create', app => 'walk', type => 'start',
			when => 'at dinner', text => 'Start a walk at dinner?', final => 1,
		},
		'"at <meal>" names the meal moment the house knows, like "after <meal>"',
	);
	is_deeply(
		help::delayed_intent_plan('I want to take a walk after dinner'),
		{
			action => 'create', app => 'walk', type => 'start',
			when => 'after dinner', text => 'Start a walk after dinner?', final => 1,
		},
		'"after <meal>" still reads the same meal moment',
	);
	is_deeply(
		help::delayed_intent_plan('I want to take a walk at dinner time'),
		{
			action => 'create', app => 'walk', type => 'start',
			when => 'at dinner time', text => 'Start a walk at dinner time?', final => 1,
		},
		'"at <meal> time" is the same meal moment, kept in the staged words',
	);
	is_deeply(
		help::delayed_intent_plan('I want to take a walk after dinner time'),
		{
			action => 'create', app => 'walk', type => 'start',
			when => 'after dinner time', text => 'Start a walk after dinner time?', final => 1,
		},
		'"after <meal> time" is the same meal moment too',
	);
	is_deeply(
		help::delayed_intent_plan('I want to take a walk around dinner time'),
		{
			action => 'create', app => 'walk', type => 'start',
			when => 'around dinner time', text => 'Start a walk around dinner time?', final => 1,
		},
		'"around <meal> time" is the same meal moment, kept in the staged words',
	);
	is_deeply(
		help::delayed_intent_plan('I want to take a walk about dinner time'),
		{
			action => 'create', app => 'walk', type => 'start',
			when => 'about dinner time', text => 'Start a walk about dinner time?', final => 1,
		},
		'"about <meal> time" is the same meal moment too',
	);
	is_deeply(
		help::delayed_intent_plan('I want to take a walk near lunch'),
		{
			action => 'create', app => 'walk', type => 'start',
			when => 'near lunch', text => 'Start a walk near lunch?', final => 1,
		},
		'"near <meal>" names the meal moment with no "time" needed',
	);
	is_deeply(
		help::delayed_intent_plan('I want to start sausages in 5 minutes'),
		{
			action => 'create', app => 'sausages', type => 'start',
			when => 'in 5 minutes', text => 'Start sausages in 5 minutes?', final => 1,
		},
		'any known appointment app takes the same delayed start',
	);
	is_deeply(
		help::delayed_intent_plan('I want to take a walk now'),
		{
			action => 'create', app => 'walk', type => 'start',
			when => 'now', text => 'Start a walk now?', final => 1,
		},
		'a trailing now stages it at once instead of asking again',
	);

	# A bare activity asks, and the ask carries what the answers finish.
	my $ask = help::delayed_intent_plan('I want to take a walk');
	is($ask->{'action'}, 'say', 'a bare activity is a question, not a staged write');
	is($ask->{'text'}, 'Now, or in a minute?', 'the question offers the two answers');
	is($ask->{'final'}, 1, 'the question is final so the model is not asked');
	my $held = $ask->{'pending_choice'};
	is($held->{'action'}{'action'}, 'create', 'the held request is a create');
	is($held->{'action'}{'app'}, 'walk', 'for the activity the person named');
	is($held->{'action'}{'type'}, 'start', 'as a start');
	is_deeply([ map { $_->{'label'} } @{ $held->{'candidates'} || [] } ],
		[ 'Now', 'In a minute' ], 'with the two answers the question offered');
	ok(!$held->{'single'}, 'two answers, not a yes/no');

	# "in the park" is not a moment: it is still a bare walk, so it asks.
	my $park = help::delayed_intent_plan('I want to take a walk in the park');
	is($park->{'action'}, 'say', 'a place, not a moment, still asks');

	is(help::delayed_intent_plan('tell me a story about the weather'), undef,
		'an unrelated sentence is not captured');
	is(help::delayed_intent_plan('I want to talk about dinner'), undef,
		'a want that only mentions dinner is not a staged meal moment');
	is(help::delayed_intent_plan('tell me about dinner time'), undef,
		'a sentence about dinner time is not a staged meal moment');
	is(help::delayed_intent_plan('I want to buy milk'), undef,
		'a want with no known activity is left to the model');
	is(help::delayed_intent_plan('I want to start a timer'), undef,
		'a timer keeps its own start, not an appointment');
	is(help::delayed_intent_plan('I want to start music'), undef,
		'music keeps its own transport, not an appointment');

	# The answer to the question, read from the held request.
	my $now = help::delayed_intent_answer('now', $held);
	is_deeply($now, {
		action => 'create', app => 'walk', type => 'start',
		text => 'Start a walk now?', final => 1,
	}, 'a bare "now" stages the held walk at once');
	my $later = help::delayed_intent_answer('in a minute', $held);
	is_deeply($later, {
		action => 'create', app => 'walk', type => 'start',
		when => 'in a minute', text => 'Start a walk in a minute?', final => 1,
	}, 'a bare "in a minute" stages the held walk then');
	my $five = help::delayed_intent_answer('in 5 minutes', $held);
	is($five->{'when'}, 'in 5 minutes', 'any span completes the held start');
	my $half = help::delayed_intent_answer('in half an hour', $held);
	is($half->{'when'}, 'in half an hour', 'a looser span answers the held start too');
	is(help::delayed_intent_answer('yes', $held), undef,
		'a bare yes is the confirmation path, not the moment answer');
	is(help::delayed_intent_answer('what is the weather', $held), undef,
		'an unrelated line does not consume the held start');

	# The stage route resolves the plan's words the way the clock does, so the
	# walk is staged a minute ahead, not at the moment the person typed it.
	{
		local *subs::rightNow = sub { 1800000000000 };
		is(Manager::guide_when_ms('in a minute'), 1800000000000 + 60_000,
			'the staged "in a minute" lands one minute ahead');
	}
}

# ------------------------------- the clock and the wider spans on house time
# The house clock is the zone the person reads, not the box's: a bare "at 3pm"
# still ahead today keeps its day, one already behind rolls to tomorrow, and a
# span ("in 5 minutes") is a length from now that never rolls. The looser spans
# and the meals resolve as the same words read anywhere else in the house.
{
	local *subs::appointment_names = sub { { walk => 1 } };
	local *subs::unformat_name = sub {
		my $s = lc($_[0] // '');
		$s =~ s/[^a-z0-9]+/_/g;
		$s =~ s/^_+|_+$//g;
		return $s;
	};
	local *subs::guide_name_normalize = sub {
		my $s = lc($_[0] // '');
		$s =~ s/[^\p{L}\p{N}]+//g;
		return $s;
	};
	local *subs::guide_aka_read = sub { {} };
	local *subs::guide_aliases_read = sub { {} };
	local *subs::clock_zone_house = sub { 'America/New_York' };
	# no meal recorded, so the house's documented fallback hours stand
	local *subs::usual_times_for = sub { return () };
	my $house = sub {
		return subs::clock_zone_text($_[0], 'America/New_York', '%Y-%m-%d %H:%M');
	};
	my $resolved = sub {
		my $plan = help::delayed_intent_plan($_[0]);
		return undef unless ref $plan eq 'HASH' && defined $plan->{'when'};
		return $house->(Manager::guide_when_ms($plan->{'when'}));
	};

	# 21:00 UTC is 16:00 in the house zone.
	{
		local *subs::rightNow = sub { timegm(0, 0, 21, 13, 11, 2026) * 1000 };
		is($resolved->('I want to take a walk at 3pm'), '2026-12-14 15:00',
			'an "at" clock already behind the house rolls to tomorrow');
		is($resolved->('I want to take a walk at 9pm'), '2026-12-13 21:00',
			'an "at" clock still ahead today keeps today');
		is($resolved->('I want to take a walk at noon'), '2026-12-14 12:00',
			'a named hour already behind rolls like any clock');
		is($resolved->('I want to take a walk in half an hour'), '2026-12-13 16:30',
			'"in half an hour" is thirty minutes ahead');
		is($resolved->('I want to take a walk in an hour and a half'), '2026-12-13 17:30',
			'"in an hour and a half" is ninety minutes ahead');
		is($resolved->('I want to take a walk in a couple of hours'), '2026-12-13 18:00',
			'"in a couple of hours" is two hours ahead');
		is($resolved->('I want to take a walk in a few minutes'), '2026-12-13 16:05',
			'"in a few minutes" is the small five-minute default');
		is($resolved->('I want to take a walk in 5 minutes'), '2026-12-13 16:05',
			'a span is a length from now and is never rolled');
		is($resolved->('I want to take a walk after dinner'), '2026-12-13 18:00',
			'"after dinner" is the house meal today when it is still ahead');
		is($resolved->('I want to take a walk after lunch'), '2026-12-14 12:00',
			'"after lunch" rolls to tomorrow once today lunch has passed');
		is($resolved->('I want to take a walk at dinner'), '2026-12-13 18:00',
			'"at dinner" is the same house meal today when it is still ahead');
		is($resolved->('I want to take a walk at dinner time'), '2026-12-13 18:00',
			'"at dinner time" is the same house meal today when it is still ahead');
		is($resolved->('I want to take a walk after dinner time'), '2026-12-13 18:00',
			'"after dinner time" is the same house meal today too');
		is($house->(Manager::time_machine_resolve('at dinner time', timegm(0, 0, 21, 13, 11, 2026) * 1000)),
			'2026-12-13 18:00', 'the time machine alone reads "at dinner time" as the meal');
		is($house->(Manager::time_machine_resolve('after dinner time', timegm(0, 0, 21, 13, 11, 2026) * 1000)),
			'2026-12-13 18:00', 'and "after dinner time" the same way');
		is($resolved->('I want to take a walk around dinner time'), '2026-12-13 18:00',
			'"around dinner time" is the house meal today when it is still ahead');
		is($resolved->('I want to take a walk about dinner time'), '2026-12-13 18:00',
			'"about dinner time" is the same house meal today');
		is($resolved->('I want to take a walk near dinner'), '2026-12-13 18:00',
			'"near dinner" is the same house meal today too');
		is($house->(Manager::time_machine_resolve('around dinner time', timegm(0, 0, 21, 13, 11, 2026) * 1000)),
			'2026-12-13 18:00', 'the time machine alone reads "around dinner time" as the meal');
		is($house->(Manager::time_machine_resolve('about dinner time', timegm(0, 0, 21, 13, 11, 2026) * 1000)),
			'2026-12-13 18:00', 'and "about dinner time" the same way');
		# 04:57 UTC is 23:57 EST the night before: a written date keeps that
		# house time of day, so "dec 23" is the evening of the 23rd, not the
		# small hours of the 22nd in the house zone. An all-day press floored
		# the UTC reading to Dec 22.
		is($house->(Manager::time_machine_resolve('dec 23', timegm(0, 57, 4, 22, 11, 2026) * 1000)),
			'2026-12-23 23:57', 'a written date is read with the house time of day, not the box UTC');
		my $around_clock = help::delayed_intent_plan('I want to take a walk around 3pm');
		is($around_clock->{'action'}, 'say',
			'"around 3pm" is a clock the meal matcher leaves alone');
		ok(!defined $around_clock->{'when'},
			'and it stages no meal moment, exactly as before');
		is($resolved->('I want to take a walk at lunch'), '2026-12-14 12:00',
			'"at lunch" rolls to tomorrow once today lunch has passed');
	}

	# The minute of grace: a clock a few seconds behind is still today's.
	{
		local *subs::rightNow = sub { timegm(30, 0, 20, 13, 11, 2026) * 1000 };
		is($resolved->('I want to take a walk at 3pm'), '2026-12-13 15:00',
			'a clock within the grace stays on its day');
	}

	# Once the meal has passed, "after dinner" is tomorrow's.
	{
		local *subs::rightNow = sub { timegm(0, 0, 1, 14, 11, 2026) * 1000 };
		is($resolved->('I want to take a walk after dinner'), '2026-12-14 18:00',
			'"after dinner" rolls to tomorrow once today dinner has passed');
		is($resolved->('I want to take a walk at dinner'), '2026-12-14 18:00',
			'"at dinner" rolls to tomorrow the same way');
		is($resolved->('I want to take a walk at dinner time'), '2026-12-14 18:00',
			'"at dinner time" rolls to tomorrow once today dinner has passed');
		is($resolved->('I want to take a walk after dinner time'), '2026-12-14 18:00',
			'"after dinner time" rolls to tomorrow the same way');
		is($resolved->('I want to take a walk around dinner time'), '2026-12-14 18:00',
			'"around dinner time" rolls to tomorrow once today dinner has passed');
		is($resolved->('I want to take a walk about dinner time'), '2026-12-14 18:00',
			'"about dinner time" rolls to tomorrow the same way');
	}

	# A moment said with a day word pins that day.
	{
		local *subs::rightNow = sub { timegm(0, 0, 21, 13, 11, 2026) * 1000 };
		my $plan = help::delayed_intent_plan('I want to take a walk tomorrow at 3pm');
		is($plan->{'when'}, 'tomorrow at 3pm', 'the day word stays in the staged moment');
		is($house->(Manager::guide_when_ms($plan->{'when'})), '2026-12-14 15:00',
			'and it is read on the house clock, not the box\'s');
		is(help::delayed_intent_plan('tell me about dinner'), undef,
			'a sentence about dinner is not a delayed start');
	}
}


{
	my $plan = help::capabilities_query_plan('start sausages cooking');
	is_deeply($plan->{'terms'}, [ 'sausages', 'cooking' ],
		'only the object words score, never the verb');
	is_deeply($plan->{'verbs'}, [ 'start' ], 'the verb is recorded apart');
	ok(!$plan->{'general'}, 'a specific command is not a general question');

	$plan = help::capabilities_query_plan('start a timer');
	is_deeply($plan->{'terms'}, [ 'timer' ], '"start a timer" scores on timer');

	$plan = help::capabilities_query_plan('start');
	is_deeply($plan->{'terms'}, [], 'a bare verb leaves no object term');
	ok(!$plan->{'general'}, 'and it is not a general question either');

	$plan = help::capabilities_query_plan('what can you do');
	ok($plan->{'general'}, 'a plain "what can you do" is the catalogue question');
	is_deeply($plan->{'terms'}, [], 'with no object words');

	$plan = help::capabilities_query_plan('what can you do with music');
	ok(!$plan->{'general'}, 'a general question with an object is a search');
	is_deeply($plan->{'terms'}, [ 'music' ], 'and scores on the object');
	$plan = help::capabilities_query_plan('set the volume to 30');
	is_deeply($plan->{'terms'}, [ 'volume' ], 'a numeric value is an argument, not an object word');
}

# --------------------------------------------- the capabilities executor
{
	local *subs::setting_grabber = sub { return '' };
	local *subs::agent_tool_active_bindings = sub { return [] };
	local *subs::unformat_name = sub {
		my $s = lc($_[0] // '');
		$s =~ s/[^a-z0-9]+/_/g;
		$s =~ s/^_+|_+$//g;
		return $s;
	};
	my $c = bless {}, 'FakeCapController';

	my $sausages = Manager::guide_verb_execute($c,
		{ action => 'capabilities', query => 'start sausages cooking' });
	is($sausages, "I can't do that.",
		'the verb no longer matches and the miss is a plain refusal');
	unlike($sausages, qr/clock timer/, 'the clock timer is not in the answer');
	unlike($sausages, qr/games launch/, 'the games launch is not in the answer');
	unlike($sausages, qr/network vpn/, 'the VPN action is not in the answer');
	unlike($sausages, qr/notes dictate/, 'the notes dictate action is not in the answer');

	my $timer = Manager::guide_verb_execute($c,
		{ action => 'capabilities', query => 'start a timer' });
	like($timer, qr/clock timer/, 'the object word still finds the Clock timer');
	unlike($timer, qr/games launch/, 'and does not spread to the game list');

	my $general = Manager::guide_verb_execute($c,
		{ action => 'capabilities', query => 'what can you do' });
	like($general, qr/^  \S+ \S+/m, 'a plain "what can you do" still lists action lines');
	unlike($general, qr/I can do that:/, 'without claiming a specific request');
	like($general, qr/^  \S+ \S+/m, 'and the list carries real action lines');
	unlike($general, qr/Tell me what you want to do/,
		'a general question is not the empty ask');
}

# ------------------------------------------------------------- the prompt
{
	my $src = read_file("$root/perl/help.pl");
	like($src, qr/give it the person's object words/,
		'the prompt hands capabilities the object words');
	like($src, qr/not the command verb/,
		'the prompt keeps the command verb out of the query');
	like($src, qr/Never read its list back as the answer to a/,
		'the prompt forbids reading the catalogue back as an answer');
	like($src, qr/If it returns nothing,\s+say in one short sentence that you cannot do it/,
		'the prompt declines when capabilities is empty');
}

# ------------------------------------------------------ the answer cache key
{
	my $key = Manager::_guide_answer_key('start sausages', 'act', '', 'dev');
	like($key, qr/\Av3\x1f/, 'the answer cache key carries the version prefix');
	isnt($key, join("\x1f", 'start sausages', 'act', '', 'dev'),
		'an unversioned key cannot answer the corrected turn');
	my $sub = Manager::_guide_answer_subcontext($key);
	like($sub, qr/\A[0-9a-f]{64}\z/, 'the subcontext is the versioned key digest');
}

done_testing();
