# tests-for: perl/help.pl lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm public/js/manager/help.js public/js/manager/help/02_converse_coding_wiring.js public/js/manager/thejawn_companion.js
# covers:    The deterministic intents that replaced the model on the confounded
#           live turns. media_intent_plan turns "open music and play X" into one
#           play_music action (never open_app alone) and "next/previous chapter,
#           episode or track" into the Music transport step. quick_reply_plan
#           closes a completion acknowledgment ("you did complete it
#           successfully") with a plain Done and never catches a question. The
#           time-of-day branch of data_plan_question reads the
#           appointments_timeofday rollup when it exists and formats avg_start_min
#           as local HH:MM; it accepts start/begin/have/eat/do/go/drink/... and a
#           no-verb "my usual <app> time" shape, reads the named day or the
#           weekday/weekend row, and says the verb back; a missing table, an
#           unknown app or an empty read stays with the model. POST /manager/help/act answers a recognised intent
#           without calling the model and marks the reply final, and the browser
#           wiring stops after a final action. A delayed start reaches the act
#           route as a create/start with its moment and question; a bare activity
#           asks Now, or in a minute? and the next line, "in a minute", completes
#           the held start without the model. The staged create asks with the
#           plan's own question, and the bubble's bare yes promotes it. A meal
#           moment said "around dinner time" stages the same start as "at
#           dinner time".

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json decode_json);
use JawnOSTest;

require './perl/help.pl';

subs::preload($_) for qw(
	guide_turn_open update_database guide_resolve_action guide_appointment_intent
	guide_birthday_intent guide_own_birthday_text guide_name_phonetic guide_name_sounds
	birthday_directory saved_birthday_ms resolve_when clock_zone_adopt
);
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'intents-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');

# ---- media: open <app> and play <query> ------------------------------------
{
	my $got = help::media_intent_plan('open music and play jazz');
	is_deeply($got, { action => 'play_music', query => 'jazz', final => 1 },
		'open music and play jazz is one play_music action');

	$got = help::media_intent_plan('music and play jazz');
	is_deeply($got, { action => 'play_music', query => 'jazz', final => 1 },
		'the bare app-and-play shape also plays');

	$got = help::media_intent_plan('open the music app and play some jazz');
	is_deeply($got, { action => 'play_music', query => 'some jazz', final => 1 },
		'the app word and the named query both read');

	$got = help::media_intent_plan('open music and play');
	is_deeply($got, { action => 'play_music', query => 'music', final => 1 },
		'a bare play with no query resumes music');

	is(help::media_intent_plan('open video and play jazz'), undef,
		'only music takes the open-and-play intent');
	is(help::media_intent_plan('play jazz'), undef,
		'a play with no app and no "and" stays with the model');

	$got = help::play_media_intent_plan('play jazz');
	is_deeply($got, { action => 'play_music', query => 'jazz', final => 1 },
		'a named play is one play_music action, not an app action');

	$got = help::play_media_intent_plan('Play Star Trek Season 2.');
	is_deeply($got, { action => 'play_music', query => 'star trek season 2', final => 1 },
		'a named show and season plays through play_music');

	is(help::play_media_intent_plan('play something'), undef,
		'a play that names nothing stays with the player');

	is(help::play_media_intent_plan('play jazz and remind me to call mom'), undef,
		'a play with a second write intent is not claimed');
	is(help::media_intent_plan('open music'), undef,
		'opening music alone is not the play intent');
}

# ---- media: transport and chapters -----------------------------------------
{
	my $got = help::media_intent_plan('next chapter');
	is_deeply($got, {
		action => 'app', app => 'music', do => 'transport',
		params => { action => 'chapter_next' }, final => 1,
	}, 'next chapter steps a chapter, not the episode queue');

	$got = help::media_intent_plan('go to the previous chapter');
	is_deeply($got->{'params'}, { action => 'chapter_prev' },
		'previous chapter steps back a chapter');

	is(help::media_intent_plan('go to the previous episode'), undef,
		'an episode step stays with the media tool');

	$got = help::media_intent_plan('skip to the next track');
	is_deeply($got->{'params'}, { action => 'next' },
		'skip to the next track steps forward');

	for my $case (
		[ 'play', 'play' ],
		[ 'pause', 'pause' ],
		[ 'pause the music', 'pause' ],
		[ 'resume', 'resume' ],
		[ 'unpause', 'resume' ],
		[ 'stop', 'stop' ],
		[ 'next', 'next' ],
		[ 'previous', 'prev' ],
		[ 'previous track', 'prev' ],
	) {
		my ($question, $action) = @{$case};
		my $intent = help::media_intent_plan($question);
		is($intent && $intent->{'params'}{'action'}, $action,
			"\"$question\" is the $action transport step");
	}

	is(help::media_intent_plan('what is next'), undef,
		'next without a media word is not the transport');
	is(help::media_intent_plan('previous appointments this week'), undef,
		'previous without chapter/episode/track is not the transport');
	my $named_play = help::play_media_intent_plan('play jazz');
	is($named_play && $named_play->{'action'}, 'play_music',
		'a named play is not the bare transport');
}

# ---- media: relative seek --------------------------------------------------
{
	for my $case (
		[ 'fast forward 2 minutes', 120 ],
		[ 'fast forward by 90 seconds', 90 ],
		[ 'skip ahead 1 minute', 60 ],
		[ 'jump forward 30 seconds', 30 ],
		[ 'rewind 30 seconds', -30 ],
		[ 'skip back 2 minutes', -120 ],
		[ 'jump back 10 seconds', -10 ],
		[ 'fast forward', 30 ],
		[ 'rewind', -30 ],
		[ 'seek forward 30 seconds', 30 ],
		[ 'seek back 45s', -45 ],
		[ 'fast forward the music by 30 seconds', 30 ],
		[ 'rewind the song 20 seconds', -20 ],
	) {
		my ($question, $delta) = @{$case};
		is_deeply(
			help::media_intent_plan($question),
			{
				action => 'app', app => 'music', do => 'transport',
				params => { action => 'seek_delta', delta => $delta }, final => 1,
			},
			"$question seeks by $delta seconds",
		);
	}
	is(help::media_intent_plan('forward 2 hours'), undef,
		'an unsupported unit is left to the model');
	is(help::media_intent_plan('go back a track'), undef,
		'a track step is not a time seek');

	# An absolute position: m:ss reads from the raw line, and "seek to N seconds"
	# is the same kind of move.
	for my $case (
		[ 'seek to 2:30', 150 ],
		[ 'jump to 1:05', 65 ],
		[ 'seek to 90 seconds', 90 ],
	) {
		my ($question, $time) = @{$case};
		is_deeply(help::media_intent_plan($question), {
			action => 'app', app => 'music', do => 'transport',
			params => { action => 'seek_time', time => $time }, final => 1,
		}, "$question seeks to $time seconds");
	}
}

# ---- volume: this machine unless the whole house ---------------------------
{
	my $self = sub {
		my ($params) = @_;
		return { action => 'app', app => 'sound', do => 'set_volume', final => 1, params => $params };
	};
	is_deeply(help::media_intent_plan('turn the volume up to 43'),
		$self->({ volume => '43', target => 'self' }),
		'"up to 43" is an absolute level on this machine');
	is_deeply(help::media_intent_plan('set the volume to 20'),
		$self->({ volume => '20', target => 'self' }),
		'a named level is absolute');
	is_deeply(help::media_intent_plan('volume 30'),
		$self->({ volume => '30', target => 'self' }),
		'a bare percentage is a level');
	is_deeply(help::media_intent_plan('turn up the volume'),
		$self->({ delta => '10', target => 'self' }),
		'a bare turn up is a +10 step');
	is_deeply(help::media_intent_plan('turn down the volume by 5'),
		$self->({ delta => '-5', target => 'self' }),
		'a named step goes down');
	is_deeply(help::media_intent_plan('turn the whole house volume up to 60'),
		$self->({ volume => '60', target => 'all' }),
		'"whole house" moves every room');
	is(help::media_intent_plan('set the volume to 3'), undef,
		'an out-of-range level stays with the model');
	is_deeply(help::media_intent_plan('what is the currently volume?'),
		{ action => 'app', app => 'sound', do => 'volume', final => 1 },
		'a current-volume question reads the volume capability');
	is_deeply(help::media_intent_plan('what volume am I at?'),
		{ action => 'app', app => 'sound', do => 'volume', final => 1 },
		'...in the at shape too');
	{
		local $TODO = 'a last-watched read does not exist yet: media mode=last plays the last episode (MediaVoice::_media_last_answer), so a question must not wire to it - needs play-history shaped as a read first';
		is_deeply(help::media_intent_plan('what was the last thing I watched in Music?'),
			{ action => 'media', mode => 'last', final => 1 },
			'the last watched thing reads the media last mode, not a surrender');
	}
	is_deeply(help::media_intent_plan('where am I?'),
		{ action => 'travel', mode => 'where', when => 'now', final => 1 },
		'where am I reads the travel where at now');
}

# ---- completion acknowledgments --------------------------------------------
{
	foreach my $line (
		'you did complete it successfully',
		'it completed successfully',
		'you completed it',
		'it worked',
		'that worked',
		'done successfully',
		'yes it did',
		'you did it',
	) {
		is_deeply(help::quick_reply_plan($line), { action => 'say', text => 'Done.', final => 1 },
			"\"$line\" is a completion acknowledgment");
	}

	is(help::quick_reply_plan('did you complete it?'), undef,
		'a question is never an acknowledgment');
	is(help::quick_reply_plan('did you complete it'), undef,
		'an unpunctuated question is still a question');
	is(help::quick_reply_plan('play music'), undef,
		'an ordinary request is not an acknowledgment');
	is(help::quick_reply_plan('it worked yesterday'), undef,
		'a longer sentence is left to the model');
}

# ---- the learned start time ------------------------------------------------
{
	my $present = 1;
	local *subs::appointment_names = sub { { dinner => 1, lunch => 1, coffee => 1, bed => 1, music => 1 } };
	local *subs::unformat_name = sub { lc $_[0] };
	local *subs::guide_name_normalize = sub { lc $_[0] };
	local *subs::guide_aka_read = sub { {} };
	local *subs::guide_aliases_read = sub { {} };
	local *subs::usual_times_for = sub { return () };
	local *subs::clock_zone_house = sub { return '' };
	local *subs::clock_zone_adopt = sub { return undef };
	local *subs::data_catalog_table = sub {
		my ($table) = @_;
		return undef unless $present && $table eq 'appointments_timeofday';
		return {
			name => 'appointments_timeofday',
			columns => [
				{ name => 'app' }, { name => 'kind' }, { name => 'avg_start_min' },
			],
		};
	};
	my @seen;
	local *subs::data_query_run = sub {
		my ($plan) = @_;
		push @seen, $plan;
		return { ok => 1, rows => [ { avg_start_min => 1110 } ], row_count => 1, columns => ['app', 'kind', 'avg_start_min'] };
	};

	my $got = help::data_plan_question('what time do I usually start dinner');
	is_deeply($got, { action => 'say', text => 'You usually start dinner around 18:30.', final => 1 },
		'the learned start time is said as local HH:MM');
	is($seen[0]{'table'}, 'appointments_timeofday', 'the plan reads the time-of-day table');
	is($seen[0]{'metric'}, 'rows', 'the plan takes rows');
	is_deeply($seen[0]{'filters'},
		[ { column => 'app', op => '=', value => 'dinner' },
		  { column => 'kind', op => '=', value => 'all' } ],
		'the plan filters the app and the all-kind row');
	is($seen[0]{'limit'}, 1, 'one row is enough');

	# The "when" shape reads the same table.
	$got = help::data_plan_question('when do I usually start music');
	is($got->{'text'}, 'You usually start music around 18:30.', 'the when shape answers too');

	# The verb the person used is said back, and a shape with no verb answers as
	# "your usual <app> time".
	$got = help::data_plan_question('what time do I usually have lunch');
	is($got->{'text'}, 'You usually have lunch around 18:30.', 'have is said back');
	$got = help::data_plan_question('what time do I usually eat lunch');
	is($got->{'text'}, 'You usually have lunch around 18:30.', 'eat is said as have');
	$got = help::data_plan_question('what time do I usually drink coffee');
	is($got->{'text'}, 'You usually drink coffee around 18:30.', 'drink is read too');
	$got = help::data_plan_question('what times do I usually drink coffee');
	is($got->{'text'}, 'You usually drink coffee around 18:30.', 'the plural times shape is read too');
	$got = help::data_plan_question('what time do I usually go to bed');
	is($got->{'text'}, 'You usually go to bed around 18:30.', 'go to keeps its preposition');
	$got = help::data_plan_question('what is my usual lunch time');
	is($got->{'text'}, 'Your usual lunch time is around 18:30.', 'the no-verb shape says usual time');
	$got = help::data_plan_question("what's my usual lunch time");
	is($got->{'text'}, 'Your usual lunch time is around 18:30.', 'the apostrophe shape says usual time');
	$got = help::data_plan_question('my usual dinner time');
	is($got->{'text'}, 'Your usual dinner time is around 18:30.', 'the bare my-usual shape works');

	# A named day, weekdays and the weekend each read their own rollup row.
	$got = help::data_plan_question('what time do I usually start dinner on Saturday');
	is($seen[-1]{'filters'}[1]{'value'}, 'saturday', 'a named day reads its own row');
	is($got->{'text'}, 'On Saturday, you usually start dinner around 18:30.', 'the answer names the day');
	$got = help::data_plan_question('what time do I usually start dinner on weekdays');
	is($seen[-1]{'filters'}[1]{'value'}, 'weekday', 'weekdays have their own row');
	is($got->{'text'}, 'On weekdays, you usually start dinner around 18:30.', 'the answer names weekdays');
	$got = help::data_plan_question('what time do I usually start dinner on the weekend');
	is($seen[-1]{'filters'}[1]{'value'}, 'weekend', 'the weekend has its own row');
	is($got->{'text'}, 'On weekends, you usually start dinner around 18:30.', 'the answer names the weekend');

	# The Clock's clusters win over the rollup's single mean: two times are named.
	{
		local *subs::usual_times_for = sub { return ([9, 50], [14, 10]) };
		$got = help::data_plan_question('what time do I usually drink coffee');
		is($got->{'text'}, 'You usually drink coffee around 09:50 and 14:10.', 'two peaks are named');
		$got = help::data_plan_question('what time do I usually start dinner on Saturday');
		is($got->{'text'}, 'On Saturday, you usually start dinner around 09:50 and 14:10.', 'the day leads a multi-peak answer');
	}
	# An empty cluster read falls back to the rollup mean.
	{
		local *subs::usual_times_for = sub { return () };
		$got = help::data_plan_question('what time do I usually have lunch');
		is($got->{'text'}, 'You usually have lunch around 18:30.', 'an empty cluster read uses the rollup mean');
	}

	is(help::data_plan_question('what time do I usually start laundry'), undef,
		'an app the house does not know is left to the model');
	my $only = help::data_plan_question('what time do I usually start music', only => 'timeofday');
	is_deeply($only, { action => 'say', text => 'You usually start music around 18:30.', final => 1 },
		'the timeofday-only branch still answers');

	$present = 0;
	is(help::data_plan_question('what time do I usually start dinner'), undef,
		'a missing time-of-day table leaves the question to the model');
	is(help::data_plan_question('what time do I usually start dinner', only => 'timeofday'), undef,
		'the timeofday-only branch also refuses without the table');
	$present = 1;

	local *subs::data_query_run = sub { return { ok => 1, rows => [], row_count => 0, columns => [] } };
	is(help::data_plan_question('what time do I usually start dinner'), undef,
		'an empty read leaves the question to the model');
}

# ---- an app recall is the recall verb ---------------------------------------
{
	is_deeply(
		subs::guide_resolve_action({ action => 'app', app => 'programming', do => 'recall',
			params => { mode => 'pace', period => 'this week' } }),
		{ action => 'recall', mode => 'pace', period => 'this week', app => 'programming' },
		'app do=recall with recall params becomes the recall verb');
	is_deeply(
		subs::guide_resolve_action({ action => 'app', app => 'music', do => 'transport',
			params => { action => 'play' } }),
		{ action => 'app', app => 'music', do => 'transport', params => { action => 'play' } },
		'another app do is untouched');
	is_deeply(
		subs::guide_resolve_action({ action => 'app', app => 'settings', do => 'setting_read',
			params => { app => 'music', setting => 'volume' } }),
		{ action => 'app', app => 'configure', do => 'setting_read',
			params => { app => 'music', setting => 'volume' } },
		'a do only one app carries lands on that app, not a hallucinated one');

	# A follow-up correction ("i meant 2027") reaches the model as an app action
	# on the person's own app, which carries no such do. No app action carries
	# "update", so it is the Guide's update verb and its params move up.
	{
		local *subs::guide_resolve_target = sub {
			return { ok => 1, target => { app => 'brian_coulbeck', uuid => 'person-uuid',
				kind => 'person', name => 'Brian Coulbeck' } };
		};
		local *subs::guide_target_label = sub { return 'Brian Coulbeck (person)' };
		my $up = subs::guide_resolve_action({ action => 'app', app => 'brian_coulbeck',
			do => 'update', params => { when => '2027-01-14T15:00', title => 'Brian Coulbeck' } });
		is($up->{'action'}, 'update', 'app do=update becomes the update verb');
		is($up->{'when'}, '2027-01-14T15:00', 'and its nested moment is lifted');
		is($up->{'title'}, 'Brian Coulbeck', 'and its nested title is lifted');
		is($up->{'app'}, 'brian_coulbeck', 'and keeps the person app it named');
		ok(!exists $up->{'do'}, 'the app action do is gone');
	}
}

# ---- an appointment reached through the in-front app's create --------------
# The live turn "start an appointment with brian couldbeck on jan 14 2027 3pm"
# chose office_app's declared create, which requires a document kind, and
# failed. An appointment asked for in words is the Guide's own create: re-shape
# it with only the fields the model wrote, and never take a document, sheet,
# playlist or another app's create.
{
	local *subs::guide_resolve_target = sub {
		my ($text) = @_;
		if (lc($text // '') =~ /brian\s+could?beck/) {
			return { ok => 1, target => { app => 'brian_coulbeck', uuid => 'person-uuid',
				kind => 'person', name => 'Brian Coulbeck' } };
		}
		return { ok => 0, reason => 'none', candidates => [] };
	};
	local *subs::guide_target_label = sub { return 'Brian Coulbeck (person)' };

	my $q = 'start an appointment with brian couldbeck on jan 14 2027 3pm';
	ok(subs::guide_appointment_intent($q), 'an appointment with a start verb is appointment intent');
	ok(!subs::guide_appointment_intent('what is on my calendar'), 'a read with no write verb is not');
	ok(!subs::guide_appointment_intent('make a document for the budget'), 'a request with no appointment noun is not');

	my $got = subs::guide_resolve_action({
		action => 'app', app => 'office_app', do => 'create',
		params => { kind => 'writer', name => 'Brian Coulbeck', start => '2027-01-14T15:00:00-05:00' },
	}, question => $q);
	is($got->{'action'}, 'create', 'the Office create becomes the Guide appointment create');
	is($got->{'app'}, 'brian_coulbeck', 'the named person is the appointment app');
	is($got->{'title'}, 'Brian Coulbeck', 'the title is the name the model wrote');
	is($got->{'when'}, '2027-01-14T15:00:00', 'the moment keeps the wall time, dropping the guessed offset');
	ok(!exists $got->{'do'}, 'no app action do is left');
	ok(!exists $got->{'params'}, 'the Office params are not carried');
	ok(!exists $got->{'kind'}, 'the document kind is not carried');

	my $top = subs::guide_resolve_action({
		action => 'app', app => 'office_app', do => 'create',
		title => 'Dentist', when => 'tomorrow at 3pm',
	}, question => 'book a dentist appointment for tomorrow at 3pm');
	is($top->{'action'}, 'create', 'top-level fields re-shape too');
	is($top->{'title'}, 'Dentist', 'the title is carried');
	is($top->{'when'}, 'tomorrow at 3pm', 'the moment is carried');

	my $ask = subs::guide_resolve_action({
		action => 'app', app => 'office_app', do => 'create',
		params => { kind => 'writer', title => 'Dentist' },
	}, question => $q);
	is($ask->{'action'}, 'ask', 'a title with no moment asks instead of landing at now');
	like($ask->{'text'}, qr/When should that appointment be\?/, 'the ask names the missing moment');

	my $empty = subs::guide_resolve_action({
		action => 'app', app => 'office_app', do => 'create',
		params => { kind => 'writer' },
	}, question => $q);
	is($empty->{'action'}, 'app', 'a create with no appointment field is left to fail closed');
	ok(!defined $empty->{'title'}, 'and no title is invented');

	my $claim = subs::guide_resolve_action({
		action => 'app', app => 'office_app', do => 'create',
		text => 'Appointment with Brian Coulbeck has been scheduled.',
		params => { kind => 'writer', when => '2027-01-14T15:00' },
	}, question => $q);
	is($claim->{'action'}, 'app', 'a prose claim is not taken as an appointment title');
	ok(!defined $claim->{'title'}, 'and the claim is not carried');

	# Another app's own create is the request, even beside an appointment word.
	my $doc = subs::guide_resolve_action({
		action => 'app', app => 'office_app', do => 'create',
		params => { kind => 'writer', title => 'Meeting notes' },
	}, question => 'make a document for my appointment');
	is($doc->{'action'}, 'app', 'a document request keeps its Office create');
	is($doc->{'do'}, 'create', 'its do is unchanged');
	is($doc->{'app'}, 'office_app', 'and its app is unchanged');

	my $sheet = subs::guide_resolve_action({
		action => 'app', app => 'office_app', do => 'create',
		params => { kind => 'sheet', title => 'Meeting budget' },
	}, question => 'create a sheet for the meeting');
	is($sheet->{'action'}, 'app', 'a sheet request is not an appointment');

	my $music = subs::guide_resolve_action({
		action => 'app', app => 'music', do => 'create',
		params => { title => 'Party mix' },
	}, question => 'make a playlist for the event');
	is($music->{'action'}, 'app', 'a playlist request is not an appointment');
	is($music->{'do'}, 'create', 'and keeps its create');
	is($music->{'app'}, 'music', 'and stays on music, not the only declared create owner');

	my $mix = subs::guide_resolve_action({
		action => 'app', app => 'music', do => 'create',
		params => { title => 'Party mix' },
	}, question => 'create a music playlist');
	is($mix->{'app'}, 'music', 'create a music playlist stays music');
	is($mix->{'action'}, 'app', 'and stays an app action');
	is($mix->{'do'}, 'create', 'with its create do');

	# A document request beside an appointment word is still Office's create,
	# even when the model named an app that never declared it.
	my $docGuess = subs::guide_resolve_action({
		action => 'app', app => 'programming', do => 'create',
		params => { kind => 'writer', title => 'Meeting notes' },
	}, question => 'make a document for my appointment');
	is($docGuess->{'app'}, 'office_app', 'a document request reaches Office through the rewrite');
	is($docGuess->{'do'}, 'create', 'and keeps its create');

	# "start an appointment" is the reshape's create, never a moved app action.
	my $start = subs::guide_resolve_action({
		action => 'app', app => 'office_app', do => 'create',
		params => { title => 'Dentist', when => 'tomorrow at 3pm' },
	}, question => 'start an appointment');
	is($start->{'action'}, 'create', 'start an appointment reaches the Guide create');
	is($start->{'title'}, 'Dentist', 'with the title the model wrote');
	is($start->{'when'}, 'tomorrow at 3pm', 'and its moment');
	ok(!exists $start->{'do'}, 'no app action do is left');

	# A create the request cannot be matched to is left to fail closed.
	my $unmatched = subs::guide_resolve_action({
		action => 'app', app => 'programming', do => 'create',
		params => { title => 'Something' },
	}, question => 'create a gizmo for the widget');
	is($unmatched->{'app'}, 'programming', 'an unmatched create is left as written');
	is($unmatched->{'do'}, 'create', 'and keeps its do for the executor to refuse');

	my $tune = subs::guide_resolve_action({
		action => 'app', app => 'music', do => 'create',
		params => { title => 'Party mix' },
	}, question => 'create music for the event');
	is($tune->{'action'}, 'app', 'a music create is never captured as an appointment');

	my $plain = subs::guide_resolve_action({
		action => 'app', app => 'office_app', do => 'create',
		params => { kind => 'writer', title => 'Dentist', when => 'tomorrow at 3pm' },
	}, question => 'start the blender');
	is($plain->{'action'}, 'app', 'a question with no appointment noun is left alone');

	# A declared create that already makes an appointment is the right target.
	local @gb::app_actions = (@gb::app_actions,
		{ app => 'calendar', do => 'create', kind => 'write',
			desc => 'create an appointment at a moment' });
	my $cal = subs::guide_resolve_action({
		action => 'app', app => 'calendar', do => 'create',
		params => { title => 'Dentist', when => '2027-01-14T15:00' },
	}, question => $q);
	is($cal->{'action'}, 'app', 'a create that already makes an appointment is untouched');
	is($cal->{'app'}, 'calendar', 'and keeps its own app');
	is($cal->{'do'}, 'create', 'and its own do');
}

# ---- birthdays: the seed config, the count, and the save --------------------
{
	local *subs::rightNow = sub { ts(2026, 12, 9, 16, 0, 0) };
	local *subs::clock_zone_house = sub { 'UTC' };
	local *subs::clock_zone_adopt = sub { return undef };
	local *subs::birthday_directory = sub { return { mom => 'August 26 1961' } };
	local *subs::saved_birthday_ms = sub {
		my ($name) = @_;
		return ts(1961, 8, 26, 12, 0, 0) if lc($name // '') eq 'mom';
		return undef;
	};
	local $subs::config = { birthday => 'Jan. 1 2000 12pm' };

	is(subs::guide_own_birthday_text(), '', 'the seed config birthday is not treated as theirs');
	my $got = subs::guide_birthday_intent('how many days til christmas?');
	is($got && $got->{'text'}, 'Christmas is in 16 days, on December 25.',
		'the christmas count is computed, not guessed');
	is(subs::guide_birthday_intent('how many days until my birthday?'), undef,
		'with only the seed config, the my-birthday count stays with the model');
	is(subs::guide_birthday_intent("how many days until mark twain's birthday?"), undef,
		'a birthday the house does not hold stays with the model');
	$got = subs::guide_birthday_intent("how many days until mom's birthday?");
	is($got && $got->{'text'}, "Mom's birthday is in 260 days, on August 26.",
		'a saved birthday is counted from the directory');

	my $saved;
	{
		local *subs::setting_grabber = sub { return '' };
		local *subs::setting_setter = sub { my ($a) = @_; $saved = $a; return 1 };
		$got = subs::guide_birthday_intent('my birthday is december 23rd');
	}
	is($got && $got->{'text'}, 'Noted - your birthday is December 23. That is in 14 days.',
		'saying my birthday saves it and answers with the count');
	is($saved && $saved->{'app'}, 'me', 'the save lands on the me birthdays list');
	like($saved && $saved->{'value'}, qr/Me = december 23rd/, 'and keeps the date as spoken');

	local *subs::birthday_directory = sub { return { me => 'December 23', mom => 'August 26 1961' } };
	is(subs::guide_own_birthday_text(), 'December 23',
		'the saved birthday wins over the seed config');
	$got = subs::guide_birthday_intent('how many days until my birthday?');
	is($got && $got->{'text'}, 'Your birthday is in 14 days, on December 23.',
		'my birthday counts from the saved date');
}

# ---- the speech voice --------------------------------------------------------
{
	local *subs::say_voices = sub {
		return (
			{ value => 'piper-libritts', label => 'LibriTTS-R - US', engine => 'piper', model => 'en_US-libritts_r-medium' },
			{ value => 'piper-ljspeech', label => 'LJSpeech - US female', engine => 'piper', model => 'en_US-ljspeech-medium' },
			{ value => 'piper-alba', label => 'Alba - UK female', engine => 'piper', model => 'en_GB-alba-medium' },
			{ value => 'piper-jonathan', label => 'Jonathan - US male', engine => 'piper', model => 'en_US-jonathan-medium' },
		);
	};
	local *subs::misc_setting = sub {
		my ($s) = @_;
		return $s eq 'say_voice_fallback' ? 'piper-alba' : 'piper-libritts';
	};
	my $got = help::speech_voice_plan('change the speech back to aura2 or libritts');
	is($got && $got->{'action'}, 'set_speech_voice',
		'a known voice later in the spoken list is picked');
	is($got && $got->{'value'}, 'piper-libritts', 'libritts names the LibriTTS voice');
	$got = help::speech_voice_plan('switch the voice to alba');
	is($got && $got->{'value'}, 'piper-alba', 'the voice shape reads too');
	$got = help::speech_voice_plan('change the speech to aura2');
	is($got && $got->{'action'}, 'say', 'an unknown voice is answered, not guessed');
	like($got && $got->{'text'}, qr/LibriTTS-R/, 'and the answer names the voices there are');
	is(help::speech_voice_plan('turn the volume up'), undef,
		'a volume turn is not a voice turn');
	is(help::speech_voice_plan('what is the weather'), undef,
		'an unrelated question stays with the model');
	$got = help::speech_voice_plan('what other voices can I choose?');
	is($got && $got->{'action'}, 'say', 'the voices readout is a said answer');
	like($got && $got->{'text'}, qr/LibriTTS-R - US/, 'and names the voices there are');
	like($got && $got->{'text'}, qr/Yours is set to LibriTTS-R - US/, 'including the current one');
	$got = help::speech_voice_plan('is there a jonathan model?');
	is($got && $got->{'text'}, 'Yes - Jonathan - US male is one of the speech voices.',
		'the house Jonathan voice is not denied');
	$got = help::speech_voice_plan('is there a aura2 model?');
	like($got && $got->{'text'}, qr/^No, there is not one called that\./,
		'an unheld voice is answered no, with the list');
	$got = help::speech_voice_plan('try setting it to jonathan');
	is($got && $got->{'value'}, 'piper-jonathan',
		'setting it to a held voice sets it, pronoun shape included');
	like(help::speech_voice_plan('what other voices can I choose?')->{'text'},
		qr/Fallback is Alba - UK female/, 'the readout names the fallback in use');
	$got = help::speech_voice_plan('set the fallback voice to jonathan');
	is($got && $got->{'action'}, 'set_speech_fallback', 'the fallback shape names its own write');
	is($got && $got->{'value'}, 'piper-jonathan', 'jonathan can be the fallback when aura is down');
	$got = help::speech_voice_plan('use jonathan when aura fails');
	is($got && $got->{'value'}, 'piper-jonathan', 'the use-when-it-fails shape reads too');
	$got = help::speech_voice_plan('set the fallback voice to aura2');
	is($got && $got->{'action'}, 'say', 'a cloud name cannot be the local fallback');
	$got = help::speech_voice_plan('what are the voices?');
	is($got && $got->{'action'}, 'say', 'the readout shape with are-the is read');
	like($got && $got->{'text'}, qr/Jonathan - US male/, 'and names every voice there is');
	$got = help::speech_voice_plan('list the voices please');
	is($got && $got->{'action'}, 'say', 'the list-me-the-voices shape is read');
	$got = help::speech_voice_plan('use jonathan');
	is($got && $got->{'action'}, 'set_speech_voice', 'the bare use shape sets the voice itself');
	is($got && $got->{'value'}, 'piper-jonathan', 'use jonathan picks the jonathan voice');
	$got = help::speech_voice_plan('use the jonathan voice');
	is($got && $got->{'value'}, 'piper-jonathan', 'use the X voice reads too');
	is(help::speech_voice_plan('use the health window'), undef,
		'a use that names no held voice stays with the model');
	$got = help::speech_voice_plan('what tts voice am I using?');
	is($got && $got->{'action'}, 'say', 'the current-voice question is answered straight');
	is($got && $got->{'text'}, 'You are using LibriTTS-R - US. Fallback is Alba - UK female.',
		'...naming the pick and the fallback, no panel opened');
	$got = help::speech_voice_plan('which voice are you using?');
	like($got && $got->{'text'}, qr/^You are using LibriTTS-R/, 'the which-voice shape reads too');
}

# A general analytical question never takes the timeofday-only branch.
{
	local *subs::data_catalog_table = sub { undef };
	local *subs::data_catalog_search = sub { [] };
	is(help::data_plan_question('how many appointments last week', only => 'timeofday'), undef,
		'the timeofday-only branch ignores a count question');
}

# ---- the act controller: a final intent never calls the model --------------
{
	package IntentsTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

my %act_settings;

sub act {
	my ($question, $model_text) = @_;
	my $model_calls = 0;
	my $c = IntentsTestController->new(param => {
		model => 'test-model',
		topic => '',
		context => '{}',
		page => '',
		transcript => encode_json([ { role => 'user', content => $question } ]),
	});
	{
		local *subs::rightNow = sub { 1800000000000 };
		local *subs::device_setter = sub { 'intents-test' };
		# The Guide's working memory is a setting; keep it in this hash so the
		# two turns of a delayed start see each other, and leave every other
		# setting absent as before.
		local *subs::setting_grabber = sub {
			my ($o) = @_;
			return undef unless ref $o eq 'HASH';
			return $act_settings{ ($o->{'app'} // '') . "\x1f" . ($o->{'setting'} // '') };
		};
		local *subs::setting_setter = sub {
			my ($o) = @_;
			return 0 unless ref $o eq 'HASH';
			$act_settings{ ($o->{'app'} // '') . "\x1f" . ($o->{'setting'} // '') } = $o->{'value'};
			return 1;
		};
		local *subs::ai_role_thinking_effective = sub { 0 };
		local *subs::guide_turn_prune = sub { 0 };
		local *subs::voice_funnel_resolve = sub { { ok => 0 } };
		local *subs::clock_zone_house = sub { 'UTC' };
		local *subs::clock_zone_text = sub { 'Sunday, December 06 2026, 12:00pm UTC' };
		local *help::actions_prompt = sub { '' };
		local *help::prompt_tool_set = sub { undef };
		local *help::live_verb_names = sub { { say => 1, play_music => 1, app => 1, create => 1 } };
		local *help::binding_verb_names = sub { [] };
		local *Manager::guide_resolve_action = sub { $_[0] };
		local *subs::render_in_subprocess = sub {
			my ($cc, $job, $cb) = @_;
			$model_calls++;
			$cb->($cc, { text => $model_text, thinking => '' });
		};
		# The start-time read needs the catalog and a row.
		local *subs::appointment_names = sub { { dinner => 1, music => 1, sausages => 1, walk => 1, driving => 1 } };
		local *subs::unformat_name = sub { lc $_[0] };
		local *subs::guide_name_normalize = sub { lc $_[0] };
		local *subs::guide_aka_read = sub { {} };
		local *subs::guide_aliases_read = sub { {} };
		local *subs::data_catalog_table = sub {
			my ($table) = @_;
			return undef unless $table eq 'appointments_timeofday';
			return {
				name => 'appointments_timeofday',
				columns => [ { name => 'app' }, { name => 'kind' }, { name => 'avg_start_min' } ],
			};
		};
		local *subs::data_catalog_search = sub { [] };
		local *subs::data_query_run = sub {
			return { ok => 1, rows => [ { avg_start_min => 1110 } ], row_count => 1, columns => ['app'] };
		};
		# The cluster read runs off the snapshot's real appointments; stubbed
		# away here so the rollup mean above is the answer under test.
		local *subs::usual_times_for = sub { return () };
		Manager::action_34818($c);
	}
	return ($c->{'rendered'}, $model_calls);
}

{
	my ($out, $calls) = act('open music and play jazz', '{"action":"say","text":"the model"}');
	is($out->{'action'}{'action'}, 'play_music', 'the open-and-play intent answers with play_music');
	is($out->{'action'}{'query'}, 'jazz', 'its query reaches the browser');
	is($out->{'final'}, 1, 'the reply is marked final');
	is($calls, 0, 'the model is not called');
	my $row = subs::db_query('select * from guide_turn where uuid = ?', $out->{'turn'})->hashes->[0];
	is($row->{'path'}, 'intent', 'the turn records path intent');
	is($row->{'action'}, 'play_music', 'and the action');
	is($row->{'answer'}, '', 'a client action records no answer');
}

# ---- stacked commands become one ordered program ---------------------------
{
	local *subs::appointment_names = sub { { anzupgo => 1, laydown => 1, music => 1 } };
	local *subs::guide_aka_read = sub { {} };
	local *subs::guide_aliases_read = sub { {} };

	my $got = help::guide_intent_plan('start Anzuko, play music, and put music in full screen.');
	is($got->{'action'}, 'program', 'three commands in one breath become one program');
	is(scalar @{ $got->{'steps'} || [] }, 3, 'with one step per command');
	is_deeply($got->{'steps'}[0], { action => 'create', app => 'anzupgo', type => 'start', final => 1 },
		'start Anzuko sounds out anzupgo and starts it');
	is_deeply($got->{'steps'}[1],
		{ action => 'app', app => 'music', do => 'transport', params => { action => 'play' }, final => 1 },
		'the second step plays music');
	is_deeply($got->{'steps'}[2],
		{ action => 'app', app => 'music', do => 'fullscreen', params => { value => '1' }, final => 1 },
		'and the third puts the picture in full screen');

	my $ph = help::guide_intent_plan('start ends up go.');
	is_deeply($ph, { action => 'create', app => 'anzupgo', type => 'start', final => 1 },
		'a single misheard start still resolves the app by sound');

	my $one = help::guide_intent_plan('start lay down and start and zup go.');
	is($one->{'action'}, 'program', 'the misheard second start is its own step');
	is_deeply($one->{'steps'}[0], { action => 'create', app => 'laydown', type => 'start', final => 1 },
		'first the named lay down');
	is_deeply($one->{'steps'}[1], { action => 'create', app => 'anzupgo', type => 'start', final => 1 },
		'and then the misheard anzupgo start');
}

{
	my ($out, $calls) = act('next chapter', '{"action":"say","text":"the model"}');
	is($out->{'action'}{'action'}, 'app', 'next chapter answers with the app action');
	is($out->{'action'}{'app'}, 'music', 'against music');
	is($out->{'action'}{'do'}, 'transport', 'through its transport');
	is_deeply($out->{'action'}{'params'}, { action => 'chapter_next' }, 'stepping a chapter');
	is($out->{'final'}, 1, 'the transport reply is final');
	is($calls, 0, 'the model is not called');
}

{
	my ($out, $calls) = act('start sausages', '{"action":"say","text":"the model"}');
	is($out->{'action'}{'action'}, 'create', 'start <app> is the create action');
	is($out->{'action'}{'app'}, 'sausages', 'against the appointment app');
	is($out->{'action'}{'type'}, 'start', 'with type start');
	is($out->{'final'}, 1, 'the create reply is final');
	is($calls, 0, 'the model is not called');
	my $row = subs::db_query('select * from guide_turn where uuid = ?', $out->{'turn'})->hashes->[0];
	is($row->{'path'}, 'intent', 'the turn records path intent');
	is($row->{'action'}, 'create', 'and the create action');
}

{
	my ($out, $calls) = act('I want to take a walk in a minute', '{"action":"say","text":"the model"}');
	is($out->{'action'}{'action'}, 'create', 'a delayed activity is the create action');
	is($out->{'action'}{'app'}, 'walk', 'against the walk session app');
	is($out->{'action'}{'type'}, 'start', 'as a start');
	is($out->{'action'}{'when'}, 'in a minute', 'with the moment the person named');
	is($out->{'action'}{'text'}, 'Start a walk in a minute?',
		'and the question the person answers');
	is($out->{'final'}, 1, 'the staged start is final');
	is($calls, 0, 'the model is not called');
}

{
	my ($out, $calls) = act('I want to take a walk at dinner time', '{"action":"say","text":"the model"}');
	is($out->{'action'}{'action'}, 'create', 'a meal-time activity is the create action');
	is($out->{'action'}{'app'}, 'walk', 'against the walk session app');
	is($out->{'action'}{'when'}, 'at dinner time', 'with the meal moment the person named, "time" and all');
	is($out->{'action'}{'text'}, 'Start a walk at dinner time?',
		'and the question keeps the person\'s own words');
	is($out->{'final'}, 1, 'the staged meal-time start is final');
	is($calls, 0, 'the model is not called');
}

{
	my ($out, $calls) = act('I want to take a walk around dinner time', '{"action":"say","text":"the model"}');
	is($out->{'action'}{'action'}, 'create', 'an "around <meal> time" activity is the create action');
	is($out->{'action'}{'app'}, 'walk', 'against the walk session app');
	is($out->{'action'}{'when'}, 'around dinner time', 'with the meal moment the person named, "around" and all');
	is($out->{'action'}{'text'}, 'Start a walk around dinner time?',
		'and the question keeps the person\'s own words');
	is($out->{'final'}, 1, 'the staged "around" meal-time start is final');
	is($calls, 0, 'the model is not called');
}

{
	my ($ask, $calls) = act('I want to take a walk', '{"action":"say","text":"the model"}');
	is($ask->{'action'}{'action'}, 'say', 'a bare activity asks instead of guessing a time');
	is($ask->{'action'}{'text'}, 'Now, or in a minute?', 'and offers the two answers');
	is($ask->{'final'}, 1, 'the question is final');
	is($calls, 0, 'the model is not called for the question');

	my ($out, $answers) = act('in a minute', '{"action":"say","text":"the model"}');
	is($out->{'action'}{'action'}, 'create', 'the answer completes the held start');
	is($out->{'action'}{'app'}, 'walk', 'for the activity asked about');
	is($out->{'action'}{'when'}, 'in a minute', 'at the moment the answer named');
	is($out->{'final'}, 1, 'and the completed start is final');
	is($answers, 0, 'the model is not called for the answer');
}

{
	my ($out, $calls) = act('you did complete it successfully', '{"action":"say","text":"the model"}');
	is($out->{'action'}{'action'}, 'say', 'a completion acknowledgment is a plain say');
	is($out->{'action'}{'text'}, 'Done.', 'and says Done');
	is($out->{'final'}, 1, 'the acknowledgment is final');
	is($calls, 0, 'the model is not called');
}

{
	my ($out, $calls) = act('what time do I usually start dinner', '{"action":"say","text":"the model"}');
	is($out->{'action'}{'action'}, 'say', 'the start time is said');
	is($out->{'action'}{'text'}, 'You usually start dinner around 18:30.', 'with the local HH:MM answer');
	is($out->{'final'}, 1, 'the server-side answer is final');
	is($calls, 0, 'the model is not called');
}

{
	my ($out, $calls) = act('tell me a story about the weather', '{"action":"say","text":"the model"}');
	is($out->{'action'}{'action'}, 'say', 'an unrecognised question still reaches the model');
	is($out->{'action'}{'text'}, 'the model', 'and the model answers');
	is($calls, 1, 'the model is called once');
	isnt($out->{'final'}, 1, 'an ordinary model turn is not final');
}

# ---- the browser wiring stops on a final action ----------------------------
{
	my $js = read_file(root() . '/public/js/manager/help/02_converse_coding_wiring.js');
	like($js, qr/var final = !!\(r && r\.final\)/,
		'the wiring carries final from the act response');
	like($js, qr/if \(final && result\.ok\) \{/,
		'and stops after a successful final action');
	like($js, qr/helpAgentAnswer\(obs, r && r\.turn, result\.outcome \|\| 'ran'\)/,
		'answering with the final observation and the outcome it had');
}

# The staged create the delayed start hands the browser asks with the plan's
# own question, and the bubble's bare yes promotes it through the same staged
# path every proposal uses.
{
	my $help_js = read_file(root() . '/public/js/manager/help.js');
	like($help_js, qr/typeof a\.text === 'string' && a\.text\.length/,
		'the create asks the plan question when it carries one');
	my $bubble_js = js_source('public/js/manager/thejawn_companion.js');
	like($bubble_js, qr/thejawnBubbleAffirmative\(said\)\) \{ thejawnBubbleResolveStaged\('promote'/,
		'a bare yes in the bubble promotes the staged proposal');
}

# ---- open_app takes the app the person named -------------------------------
{
	my $fixed = subs::guide_resolve_action(
		{ action => 'open_app', app => 'configure' },
		question => 'Open the music app.');
	is($fixed->{'action'}, 'open_app', 'the open is still an open_app');
	is($fixed->{'app'}, 'music', 'the app named in the question wins over a wrong model choice');

	my $kept = subs::guide_resolve_action(
		{ action => 'open_app', app => 'configure' },
		question => 'open the configure window');
	is($kept->{'app'}, 'configure', 'a request naming configure keeps it');

	my $plan = subs::guide_resolve_action(
		{ action => 'open_app', app => 'configure' },
		question => 'close the configure window and open the music app');
	is($plan->{'app'}, 'configure', 'a compound sentence is not rewritten by the simple shape');
}

done_testing();
