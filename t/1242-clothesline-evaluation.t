#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Hang.pm lib/JawnOS/Domain/Budget2.pm lib/JawnOS/Domain/Evaluation.pm lib/JawnOS/Controller/manager_misc12.pm public/js/manager/clothesline/01_timeline.js public/js/manager/intelligence.js templates/apps/clothesline/settings.html.ep templates/apps/intelligence.html.ep templates/apps/intelligence/evaluations.html.ep
# covers:    The rail as an evaluation scope. The briefing carries the learned
#            waves with their hours, the head actually hung enriched with each
#            pill's own hour, the self-test ranks and the recent hangs, so an
#            early wave can be read against the hour it usually happens. The
#            clothesline agent sends the shape-first prompt under the evaluation
#            role, attributes the run to __clothesline, banks the report and its
#            headline, and never touches the head. evaluation_agent delegates the
#            rail scope instead of walking the appointment windows. A phone or
#            tablet with no model hands Review now to a ready server or computer
#            through the same dispatched assignment the schedule uses.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Time::Local qw(timelocal);
use Mojo::JSON qw(encode_json);

require JawnOS::Domain::Hang;
require JawnOS::Domain::Budget2;
require JawnOS::Domain::Evaluation;

{
	package FakeRows;
	sub new   { my ($class, $rows) = @_; return bless { rows => $rows || [] }, $class }
	sub hashes { return Mojo::Collection->new(@{ $_[0]->{'rows'} }) }
	sub hash   { return $_[0]->{'rows'}->[0] }
}

{
	package FakeQueue;
	sub new { return bless { queued => [] }, shift }
	sub enqueue { my ($self, $task, $args, $opt) = @_; push @{ $self->{'queued'} }, { task => $task, args => $args, opt => $opt }; return 'job-1'; }
}

{
	package FakeJob;
	sub new { return bless { finished => undef, failed => undef }, shift }
	sub finish { $_[0]->{'finished'} = $_[1]; return 1 }
	sub fail { $_[0]->{'failed'} = $_[1]; return 1 }
}

use Mojo::Collection;

# ---------------------------------------------------------------- the briefing
{
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::clothesline_anticipatory_settings = sub {
		return { on => 1, next_wave => 1, on_reset => 0, days => {} };
	};
	local *subs::clothesline_house_day = sub { return ( '2026-12-11', 21, 0 ) };
	local *subs::clothesline_anticipatory_week = sub {
		return [ {
			today => 1, label => 'Friday, December 11', override => 1,
			learned => [ 'wake_up', 'coffee', 'dinner', 'sleep' ],
			phases => [
				{ key => 'w0', label => 'Morning', hour => 8,  apps => [ 'wake_up', 'coffee' ] },
				{ key => 'w1', label => 'Evening', hour => 19, apps => [ 'dinner' ] },
				{ key => 'w2', label => 'Night',   hour => 23, apps => [ 'sleep' ] },
			],
			learned_phases => [
				{ key => 'w0', label => 'Morning', hour => 8,  apps => [ 'wake_up', 'coffee' ] },
				{ key => 'w1', label => 'Evening', hour => 19, apps => [ 'dinner' ] },
				{ key => 'w2', label => 'Night',   hour => 23, apps => [ 'sleep' ] },
			],
		} ];
	};
	local *subs::clothesline_anticipatory_forecast = sub {
		return [ {
			key => '2026-12-12', label => 'Saturday, December 12', source => 'person', curated => 1,
			routines => [
				{ key => 'w0', label => 'Morning', hour => 8, at => 1_800_000_000_000, at_text => '08:00', head => [ 'wake_up', 'coffee' ] },
				{ key => 'w1', label => 'Evening', hour => 19, at => 1_800_039_600_000, at_text => '19:00', head => [ 'dinner' ] },
			],
		} ];
	};
	local *subs::clothesline_daily_hours = sub {
		return { apps => {
			wake_up => { hour => 8,  recent_days => 12, cadence => 1, due => 1 },
			coffee  => { hour => 8,  recent_days => 14, cadence => 1, due => 1 },
			dinner  => { hour => 19, recent_days => 10, cadence => 1, due => 1 },
			sleep   => { hour => 23, recent_days => 13, cadence => 1, due => 1 },
		} };
	};
	local *subs::clothesline_house_setting = sub {
		my ($app, $setting) = @_;
		return encode_json([
			{ app => 'wake_up', head => 1, wave => 0 },
			{ app => 'coffee',  head => 1, wave => 0 },
			{ app => 'sleep',   head => 1, wave => 2 },
		]) if $setting eq 'clothesline';
		return '';
	};
	local *subs::clothesline_self_test = sub {
		return {
			ok => 1, days => 14, total => 20, reach => 3,
			head => { opens => 12, taken => 11, rate => 92 },
			tail => { opens => 8, taken => 6, rate => 75 },
			ranks => [ { rank => 1, shown => 10, shown_rate => 80, opens => 8, rate => 75,
				apps => [ { app => 'sleep', taken => 1, shown => 4 } ] } ],
		};
	};
	local *subs::db_query = sub {
		my ($sql) = @_;
		if ($sql =~ /from clothesline_hangs/) {
			return FakeRows->new([ {
				timestamp => 1_800_000_000_000, source => 'learned', current_wave => 2, wave_count => 3,
				head => encode_json([ { app => 'sleep', wave => 2, rank => 1 } ]),
			} ]);
		}
		return FakeRows->new([]);
	};
	local *subs::clock_zone_text = sub { return '9:00pm EST' };
	local *subs::clock_zone_house = sub { return 'America/New_York' };
	local *subs::format_name = sub { my $n = shift; $n =~ s/_/ /g; return $n };

	my $b = &subs::clothesline_evaluation_briefing();
	is($b->{'now'}->{'hour'}, 21, 'the house hour rides along');
	is(scalar @{ $b->{'today'}->{'waves'} }, 3, 'each wave is carried');
	is($b->{'today'}->{'waves'}[2]->{'hour'}, 23, 'the night wave keeps its learned hour');
	is($b->{'today'}->{'waves'}[2]->{'apps'}[0]->{'hour'}, 23, 'the sleep step keeps its own hour');
	is(scalar @{ $b->{'head'} }, 3, 'the hung head is carried');
	is($b->{'head'}[2]->{'hour'}, 23, 'a head pill is enriched with its learned hour');
	is($b->{'self_test'}->{'reach'}, 3, 'the reach rides along');
	is($b->{'self_test'}->{'ranks'}[0]->{'missed'}[0]->{'app'}, 'sleep', 'a shown-but-not-taken pill is named');
	is(scalar @{ $b->{'recent_hangs'} }, 1, 'the recent hangs ride along');
	is($b->{'recent_hangs'}[0]->{'apps'}[0], 'sleep', 'the hung pills are named');
	is($b->{'preview'}->{'hour'}, 21, 'the 9pm preview rides along');
	is($b->{'preview'}->{'wave'}->{'label'}, 'Evening', 'at nine the evening is under way');
	is($b->{'preview'}->{'next'}->{'hour'}, 23, 'the night is the next wave');
	is($b->{'preview'}->{'next'}->{'in_minutes'}, 120, 'and it is two hours away');
	ok(!$b->{'preview'}->{'next'}->{'in_head'}, 'so it is not in the head');
	is_deeply($b->{'settings'}->{'say'}, {}, 'no hand-set say by default');
	is($b->{'week'}[0]{'curated'}, 1, 'a preprogrammed day is marked in the week');
	is(scalar @{ $b->{'week'}[0]{'planned'} || [] }, 3, 'and its own routines ride along');
	is($b->{'forecast'}[0]{'curated'}, 1, 'the preprogrammed day is forecast');
	is_deeply($b->{'forecast'}[0]{'routines'}[0]{'head'}, [qw(wake_up coffee)],
		'with the head its morning would hang');
	is_deeply($b->{'forecast'}[0]{'routines'}[1]{'head'}, [qw(dinner)],
		'and the evening its evening would hang');
}

# --------------------------------------------------------------- the agent run
{
	my (@calls, %set);
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::clock_zone_text = sub { return '9:00pm EST' };
	local *subs::clock_zone_house = sub { return 'America/New_York' };
	local *subs::clothesline_evaluation_briefing = sub { return { now => { hour => 21 } } };
	local *subs::settings_grabber = sub { return { eval_assistant => 'test-model' } };
	local *subs::setting_grabber = sub {
		my ($args) = @_;
		my $app = $args->{'app'} // '';
		my $key = $args->{'setting'} // '';
		return 'me-box' if $app eq 'me' && $key eq 'my_name';
		return 'full'   if $app eq '__clothesline' && $key eq 'evaluation_depth';
		return '';
	};
	local *subs::evaluation_agent_ready = sub { return 1 };
	local *subs::ai_role_thinking_effective = sub { return undef };
	local *subs::evaluation_model_call_role = sub {
		my ($role, $system, $user, $thinking, $opt) = @_;
		push @calls, { role => $role, app => $opt->{'app'}, run => $opt->{'run'}, system => $system, user => $user };
		return ( 'A headline about the shape.', undef );
	};
	local *subs::db_query = sub {
		my ($sql) = @_;
		if ($sql =~ /from ai_spend where run/) {
			return FakeRows->new([ { tokens_in => 10, tokens_out => 5 } ]);
		}
		return FakeRows->new([]);
	};
	local *subs::evaluation_report_for = sub { return {} };
	local *subs::evaluation_report_pieces = sub {
		return { headline => 'A headline about the shape.', chunks => [ { text => 'body' } ] };
	};
	local *subs::evaluation_headline_list = sub { return [] };
	local *subs::cache_set = sub { return 1 };
	local *subs::setting_setter = sub {
		my ($args) = @_;
		$set{ $args->{'app'} . '/' . $args->{'setting'} } = $args->{'value'};
		return 1;
	};

	my $report = &subs::clothesline_evaluation_agent();
	is($report->{'text'}, 'A headline about the shape.', 'the model answer is the report');
	is($report->{'tokens'}, 15, 'the run tokens are banked');
	is($calls[0]->{'app'}, '__clothesline', 'the call is attributed to the rail');
	is($calls[0]->{'role'}, 'eval_assistant', 'the evaluation role runs it');
	like($calls[0]->{'system'}, qr/clothesline reviewer/, 'the rail prompt is used');
	like($calls[0]->{'user'}, qr/shape of the day/, 'the shape instructions ride along');
	like($calls[0]->{'user'}, qr/head at the current house time/, 'the full report leads with the current head');
	like($calls[0]->{'system'}, qr/head can be longer than the reach/, 'the prompt explains the reach floor');
	ok(exists $set{'__clothesline/evaluation_report'}, 'the report is banked on the rail scope');
	ok(exists $set{'__clothesline/evaluation_headlines'}, 'the headline is banked for continuity');
}

# --------------------------------------------------- brief by default and retry
{
	my @calls;
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::clock_zone_text = sub { return '9:00pm EST' };
	local *subs::clock_zone_house = sub { return 'America/New_York' };
	local *subs::clothesline_evaluation_briefing = sub { return { now => { hour => 21 } } };
	local *subs::settings_grabber = sub { return { eval_assistant => 'test-model' } };
	local *subs::setting_grabber = sub { return ''; };
	local *subs::evaluation_agent_ready = sub { return 1 };
	local *subs::ai_role_thinking_effective = sub { return 1 };
	local *subs::evaluation_model_call_role = sub {
		my ($role, $system, $user, $thinking, $opt) = @_;
		push @calls, { user => $user, thinking => $thinking };
		return ( 'A brief answer.', undef );
	};
	local *subs::db_query = sub { return FakeRows->new([]) };
	local *subs::evaluation_report_for = sub { return {} };
	local *subs::evaluation_report_pieces = sub { return { headline => 'A brief answer.', chunks => [] } };
	local *subs::evaluation_headline_list = sub { return [] };
	local *subs::cache_set = sub { return 1 };
	local *subs::setting_setter = sub { return 1 };
	my $r = &subs::clothesline_evaluation_agent();
	like($calls[0]{'user'}, qr/Write one line only/, 'the clothesline review is brief by default');
	like($calls[0]{'user'}, qr/current house time/, 'the review leads with the current head');
	like($calls[0]{'user'}, qr/Keep the whole answer under 120 words/, 'and carries the hard cap');
	like($calls[0]{'user'}, qr/keeps its steps together/, 'a split routine is merged in the plan');
	like($calls[0]{'user'}, qr/moves that pill into the Night wave/, 'an early Night pill is moved');
	is($calls[0]{'thinking'}, 0, 'the brief review runs without thinking');
	like($calls[0]{'user'}, qr/candidate to exclude/, 'a repeated skip is a say candidate');
	is($r->{'text'}, 'A brief answer.', 'the brief answer is the report');
}

# ------------------------------------------------------- an empty answer is retried
{
	my @calls;
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::clock_zone_text = sub { return '9:00pm EST' };
	local *subs::clock_zone_house = sub { return 'America/New_York' };
	local *subs::clothesline_evaluation_briefing = sub { return { now => { hour => 21 } } };
	local *subs::settings_grabber = sub { return { eval_assistant => 'test-model' } };
	local *subs::setting_grabber = sub { return ''; };
	local *subs::evaluation_agent_ready = sub { return 1 };
	local *subs::ai_role_thinking_effective = sub { return 1 };
	local *subs::evaluation_model_call_role = sub {
		my ($role, $system, $user, $thinking, $opt) = @_;
		push @calls, $thinking;
		return (@calls == 1 ? (undef, 'the model returned nothing readable') : ('The retry answered.', undef));
	};
	local *subs::db_query = sub { return FakeRows->new([]) };
	local *subs::evaluation_report_for = sub { return {} };
	local *subs::evaluation_report_pieces = sub { return { headline => 'The retry answered.', chunks => [] } };
	local *subs::evaluation_headline_list = sub { return [] };
	local *subs::cache_set = sub { return 1 };
	local *subs::setting_setter = sub { return 1 };
	my $r = &subs::clothesline_evaluation_agent();
	is(scalar @calls, 2, 'an empty answer is retried once');
	is($calls[1], 0, 'the retry asks for no thinking');
	is($r->{'text'}, 'The retry answered.', 'the retry answer is used');
}

# --------------------------------------------------------------- the word cap
{
	my $long = join(' ', ('word') x 300);
	my $cut = &subs::clothesline_trim_words($long, 50);
	my @w = split /\s+/, $cut;
	ok(scalar(@w) <= 51, 'the word cap holds');
	like($cut, qr/\.\.\.$/, 'a cut report ends with an ellipsis');
}

# --------------------------------------------------------- the scope delegation
{
	my $called = 0;
	local *subs::clothesline_evaluation_agent = sub {
		$called = 1;
		return { text => 'rail report', tokens => 0 };
	};
	my $r = &subs::evaluation_agent('__clothesline');
	is($called, 1, 'evaluation_agent delegates the rail scope');
	is($r->{'text'}, 'rail report', 'the rail report is returned');
}

# ------------------------------------------------------ the head's hour gate
{
	my $start = int(time()) * 1000 - 13 * 3600 * 1000;
	my $now = $start + 13 * 3600 * 1000;
	my @lt = localtime(int($start / 1000));
	my $start_hour = $lt[2];
	my $near = ($start_hour + 13) % 24;
	my $night = ($start_hour + 15) % 24;
	local *subs::rightNow = sub { return $now };
	local *subs::clock_zone_adopt = sub { return undef };
	local *subs::clock_zone_house = sub { return 'UTC' };
	my $daily = {
		day => { start => $start },
		running => { running_night => 1 },
		apps => {
			near_step => { hour => $near },
			night_step => { hour => $night },
			running_night => { hour => $night },
			included_night => { hour => $night },
			future_step => { hour => $night },
		},
	};
	my $head = &subs::clothesline_head_horizon(
		[ { app => 'near_step' }, { app => 'night_step' }, { app => 'running_night' }, { app => 'included_night' } ],
		$daily, $now, { included_night => 'include' },
	);
	my @apps = map { $_->{'app'} } @{$head};
	is_deeply(\@apps, [ 'near_step', 'running_night', 'included_night' ],
		'a night step waits for its hour; a running or included step stays');
	my $head2 = &subs::clothesline_head_horizon(
		[ { app => 'night_step', wave => 16 }, { app => 'future_step', wave => 18 } ],
		$daily, $now, {}, 16,
	);
	is_deeply([ map { $_->{'app'} } @{$head2} ], [],
		'a far future wave waits for its hour even when it carries the current wave stamp');
}

# ------------------------------------------------------------ the reach floor
{
	my $head = [ { app => 'a', wave => 16 }, { app => 'b', wave => 16 }, { app => 'c', wave => 18 } ];
	is(scalar @{ &subs::clothesline_head_keep($head, 1, 16) }, 2, 'the reach keeps the current wave');
	is(scalar @{ &subs::clothesline_head_keep($head, 3, 16) }, 3, 'a longer reach keeps more');
	is(scalar @{ &subs::clothesline_head_keep($head, 0, 16) }, 2, 'zero reach still keeps the current wave');
	is(scalar @{ &subs::clothesline_head_keep($head, 0, undef) }, 3, 'without a current wave the old rule stays');
}

# ------------------------------------------------------ the Night bedtime guard
{
	my @today = localtime();
	my $start = timelocal(0, 0, 10, $today[3], $today[4], $today[5]) * 1000;
	my $now = $start + 11 * 3600 * 1000;
	my $night = 23;
	local *subs::clock_zone_adopt = sub { return undef };
	local *subs::clock_zone_house = sub { return 'UTC' };
	local *subs::rightNow = sub { return $now };
	local *subs::format_name = sub { my $n = shift; $n =~ s/_/ /g; return ucfirst($n); };
	my $daily = {
		day => { start => $start },
		running => { running_bed => 1 },
		apps => {
			sleep => { hour => $night },
			bed => { hour => $night },
			toothbrushing => { hour => $night },
			bedtime => { hour => $night },
			dinner => { hour => 19 },
		},
	};
	is(&subs::clothesline_night_start($daily), $night, 'the Night start is the latest bedtime step');
	my $bedtime = &subs::clothesline_bedtime_apps($daily, $night);
	ok($bedtime->{'sleep'} && $bedtime->{'bed'} && $bedtime->{'toothbrushing'} && $bedtime->{'bedtime'}, 'any bedtime app is found');
	ok(!$bedtime->{'dinner'}, 'an evening app is not a bedtime app');
	my $early = &subs::clothesline_night_guard(
		[ { app => 'dinner' }, { app => 'sleep' }, { app => 'bed' }, { app => 'toothbrushing' }, { app => 'bedtime' }, { app => 'running_bed' } ],
		$daily, $now, {},
	);
	is_deeply([ map { $_->{'app'} } @{$early} ], [ 'dinner', 'running_bed' ], 'a bedtime step waits for the Night hour');
	my $late = &subs::clothesline_night_guard(
		[ { app => 'dinner' }, { app => 'sleep' }, { app => 'bed' } ],
		$daily, $start + 15 * 3600 * 1000, {},
	);
	is_deeply([ map { $_->{'app'} } @{$late} ], [ 'dinner', 'sleep', 'bed' ], 'after the Night hour the bedtime steps stay');
	my $included = &subs::clothesline_night_guard([ { app => 'sleep' } ], $daily, $now, { sleep => 'include' });
	is_deeply([ map { $_->{'app'} } @{$included} ], [ 'sleep' ], 'an included bedtime step stays');
	my $preview = { hour => 21, wave => { key => 'w8', label => 'Evening', hour => 19, apps => [ 'Sleep', 'Walk', 'Home', 'Kook' ] } };
	is_deeply(&subs::clothesline_night_preview($preview, 23, { sleep => 1 })->{'wave'}{'apps'}, [ 'Walk', 'Home', 'Kook' ], 'the 9pm preview drops the bedtime step');
	is_deeply(&subs::clothesline_night_preview({ hour => 23, wave => { apps => [ 'Sleep' ] } }, 23, { sleep => 1 })->{'wave'}{'apps'}, [ 'Sleep' ], 'at the Night hour the preview keeps it');
}

# --------------------------------------------------- the 9pm preview boundary
{
	my $waves = [
		{ key => 'w0', label => 'Evening', hour => 19, apps => [ { app => 'dinner', name => 'dinner' } ] },
		{ key => 'w1', label => 'Night', hour => 22, apps => [ { app => 'sleep', name => 'sleep' } ] },
	];
	my $p = &subs::clothesline_head_preview($waves, 21);
	is($p->{'next'}->{'in_minutes'}, 60, 'the night is one hour away');
	ok($p->{'next'}->{'in_head'}, 'so the head carries it');
	is_deeply($p->{'next'}->{'apps'}, [ 'sleep' ], 'the preview names the next pills');
}

# ---------------------------------------------------------------- the review now
{
	my $queue = FakeQueue->new;
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::db_select = sub { return FakeRows->new([]) };
	local *subs::evaluation_agent_ready = sub { return 1 };
	local *subs::minion_grabber = sub { return $queue };
	my $error = &subs::clothesline_review_now();
	is($error, '', 'a manual review queues');
	is($queue->{'queued'}[0]{'task'}, 'appointment_evaluation', 'the evaluation job is queued');
	is_deeply($queue->{'queued'}[0]{'args'}, [ { app => '__clothesline', each_run => 1, manual => 1 } ], 'the rail is manual and each_run');

	local *subs::evaluation_agent_ready = sub { return 0 };
	local *subs::evaluation_manual_assign = sub { return '' };
	is(&subs::clothesline_review_now(), 'no evaluation agent is reachable from this machine', 'no model here refuses the review');

	local *subs::evaluation_manual_assign = sub { return 'computer' };
	is(&subs::clothesline_review_now(), '', 'a phone hands the review to a ready computer');

	local *subs::evaluation_agent_ready = sub { return 1 };
	local *subs::db_select = sub { return FakeRows->new([ { job => 'eval:__clothesline', state => 'running', at => 1_800_000_000_000 } ]) };
	my $again = FakeQueue->new;
	local *subs::minion_grabber = sub { return $again };
	is(&subs::clothesline_review_now(), '', 'a live run is not restarted');
	is(scalar @{ $again->{'queued'} }, 0, 'and nothing is queued again');
}

# ------------------------------------------------------- the manual dispatch
{
	my (@deleted, $inserted);
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::ai_house_me = sub { return 'phone' };
	local *subs::device_setter = sub { return 'mobile' };
	local *subs::ai_house_members = sub { return ( 'server1', 'table' ) };
	local *subs::db_select = sub {
		my ($table) = @_;
		return FakeRows->new([]) if ($table // '') eq 'ai_jobs';
		return FakeRows->new([
			{ signatorial => 'server1', device => 'server' },
			{ signatorial => 'table', device => 'computer' },
			{ signatorial => 'phone', device => 'mobile' },
		]) if ($table // '') eq 'remote_machines';
		return FakeRows->new([]);
	};
	local *subs::db_delete = sub { push @deleted, $_[1]{'job'} };
	local *subs::db_insert = sub { $inserted = $_[1] };
	local *subs::ai_job_rank = sub { return 0 };
	local *subs::ai_job_uuid = sub { return 'uuid-' . $_[0] };
	my $owner = &subs::evaluation_manual_assign('eval:__clothesline');
	is($owner, 'server1', 'the dispatch picks the ready server');
	is_deeply(\@deleted, ['eval:__clothesline'], 'the old assignment is cleared');
	is($inserted->{'owner'}, 'server1', 'the assignment names the server');
	is($inserted->{'state'}, 'dispatched', 'and waits for that machine to claim it');
	is($inserted->{'job'}, 'eval:__clothesline', 'under the rail scope');
	local *subs::ai_house_members = sub { return () };
	is(&subs::evaluation_manual_assign('eval:__clothesline'), '', 'no ready worker leaves the review unqueued');
}

# ------------------------------------------------------------ the review status
{
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::db_select = sub { return FakeRows->new([ { job => 'eval:__clothesline', state => 'running', at => 1_800_000_000_000 } ]) };
	local *subs::setting_grabber = sub { return encode_json([ { timestamp => 1_800_000_000_500, outcome => 'ran', tokens => 42, note => '' } ]) };
	local *subs::evaluation_report_for = sub { return { timestamp => 1_800_000_000_400, tokens => 42, model => 'test-model' } };
	my $st = &subs::clothesline_review_status();
	is($st->{'running'}, 1, 'a live job reads running');
	is($st->{'run'}{'timestamp'}, 1_800_000_000_500, 'the newest run rides along');
	is($st->{'run'}{'tokens'}, 42, 'its tokens ride along');
	is($st->{'report'}{'model'}, 'test-model', 'the report rides along');
	local *subs::db_select = sub { return FakeRows->new([ { job => 'eval:__clothesline', state => 'dispatched', at => 1_800_000_000_000 } ]) };
	is((&subs::clothesline_review_status())->{'running'}, 1, 'a dispatched job reads running until its owner claims it');
}

# ------------------------------------------------------------ the review mark
{
	local *subs::setting_grabber = sub { return encode_json([ { timestamp => 123 } ]) };
	is(&subs::clothesline_review_mark(), 123, 'the mark is the newest run');
}

# ------------------------------------------------------- a manual job runs anywhere
{
	my (@runs, $claimed, $noted);
	local *subs::vacation_active = sub { return 1 };
	local *subs::evaluation_auto_here = sub { return 0 };
	local *subs::ai_house_me = sub { return 'me-box' };
	local *subs::setting_grabber = sub { return 'me-box' };
	local *subs::settings_grabber = sub { return { eval_assistant => 'test-model' } };
	local *subs::evaluation_agent_ready = sub { return 1 };
	local *subs::ai_job_claim = sub { $claimed = 1; return 1 };
	local *subs::evaluation_agent = sub { return { text => 'ok', tokens => 7, timestamp => 123 } };
	local *subs::evaluation_run_record = sub { my ($app, $rec) = @_; push @runs, { app => $app, %$rec }; return 1 };
	local *subs::ai_job_note = sub { $noted = 1; return 1 };
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	my $job = FakeJob->new;
	&subs::appointment_evaluation_job($job, { app => '__clothesline', each_run => 1, manual => 1 });
	ok($claimed, 'a manual run claims the rail job');
	ok($noted, 'the job notes the run');
	is($runs[0]{'app'}, '__clothesline', 'the run is recorded on the rail scope');
	is($runs[0]{'outcome'}, 'ran', 'and it ran');
	is($runs[0]{'tokens'}, 7, 'and its tokens ride along');
	is(ref $job->{'finished'}, 'HASH', 'the job finishes');
}

# --------------------------------------------------- the settings save on change
{
	my %set;
	local *subs::setting_setter = sub {
		my ($a) = @_;
		$set{ ($a->{'app'} // '') . '/' . ($a->{'setting'} // '') } = $a->{'value'};
		return 1;
	};
	local *subs::setting_grabber = sub {
		my ($a) = @_;
		return $set{ ($a->{'app'} // '') . '/' . ($a->{'setting'} // '') };
	};
	local *subs::evaluation_schedule_arrange = sub { return 1 };
	local *subs::nightly_evaluation_schedule = sub { return undef };
	&subs::evaluation_cadence_apply('__clothesline', 'daily');
	is($set{'__clothesline/evaluation_cadence'}, 'daily', 'the dialog frequency is stored');
	is(&subs::evaluation_cadence('__clothesline'), 'daily', 'and read back');
}

# ---------------------------------------------------------- the dialog report
{
	local *subs::evaluation_report_pieces = sub {
		return { headline => 'A shortened headline', chunks => [ { text => '' } ] };
	};
	my $show = &subs::clothesline_report_show({ text => 'The whole one-line report, longer than the shortened headline.' });
	is($show->{'headline'}, 'The whole one-line report, longer than the shortened headline.', 'a one-line brief is shown whole');
	is($show->{'body'}, '', 'and has no body');
}
{
	local *subs::evaluation_report_pieces = sub {
		return { headline => 'Head', chunks => [ { text => 'Body' } ] };
	};
	my $show = &subs::clothesline_report_show({ text => "Head\n\nBody" });
	is($show->{'headline'}, 'Head', 'a longer report keeps its headline');
	is($show->{'body'}, 'Body', 'and its body');
}

# ------------------------------------------------------- the dialog wiring
{
	my $root = "$FindBin::Bin/..";
	my $ctrl = read_file("$root/lib/JawnOS/Controller/manager_misc12.pm");
	like($ctrl, qr/evaluation_report_for\('__clothesline'\)/, 'the settings dialog reads the rail review');
	like($ctrl, qr/evaluation_cadence_apply\('__clothesline'/, 'the dialog saves the same cadence the Intelligence app edits');
	my $tpl = read_file("$root/templates/apps/clothesline/settings.html.ep");
	like($tpl, qr/id="clothes_eval_cadence"/, 'the dialog carries the frequency select');
	like($tpl, qr/clothesline_report_show/, 'the dialog shows the last review');
	my $intel = read_file("$root/templates/apps/intelligence/evaluations.html.ep");
	like($intel, qr/__clothesline.*qw\/off hourly daily weekly monthly yearly\//, 'the rail row offers no each_run');
	like($ctrl, qr/clothesline_proposal_apply/, 'the dialog applies the suggestion');
	like($ctrl, qr/clothesline_proposal_dismiss/, 'the dialog dismisses the suggestion');
	like($tpl, qr/clothes_proposal_apply/, 'the dialog carries the Apply button');
	like($tpl, qr/clothes_eval_auto/, 'the dialog carries the automatic-apply switch');
	like($tpl, qr/clothes_eval_tokens/, 'the dialog shows the review tokens');
	like($tpl, qr/clothes_proposal_day/, 'the dialog draws the proposal rows');
	like($tpl, qr/clothes_eval_now/, 'the dialog carries the Review now button');
	like($tpl, qr/clothes_eval_note/, 'the dialog keeps a note under Review now');
	my $js = read_file("$root/public/js/manager/clothesline/01_timeline.js");
	like($js, qr{action: 'review'}, 'Review now enqueues a review');
	like($js, qr{action: 'review_status'}, 'Review now polls the status');
	like($js, qr/clotheslineReviewNote/, 'a failed review stays in the dialog');
	like($js, qr/clotheslineSaveSwitches/, 'the new controls save on change');
	like($ctrl, qr/clothesline_review_now/, 'the dialog queues the review');
	like($ctrl, qr/clothesline_review_status/, 'the dialog reads the review status');
	like($intel, qr/class="intelligence_eval_now"/, 'the Intelligence row carries Review now');
	my $intel_js = read_file("$root/public/js/manager/intelligence.js");
	like($intel_js, qr/intelligence_eval_now/, 'the Intelligence row button has a handler');
	like($intel_js, qr{action: 'review_status'}, 'the Intelligence row polls the status');
}

# ------------------------------------------------------------ the plan line
{
	my ($prose, $plan) = &subs::clothesline_evaluation_split_plan(
		"A headline.\n\nShape: fine.\nPlan: {\"days\":{\"2026-12-12\":{\"apps\":[\"coffee\",\"water\"],\"sections\":{\"coffee\":\"w0\"}}},\"note\":\"moved\"}"
	);
	is($prose, "A headline.\n\nShape: fine.", 'the plan line is stripped from the prose');
	is(ref $plan, 'HASH', 'the plan is decoded');
	is_deeply($plan->{'days'}{'2026-12-12'}{'apps'}, [ 'coffee', 'water' ], 'the plan names a day');
	my ($p2, $plan2) = &subs::clothesline_evaluation_split_plan("A headline.\nPlan: none");
	is($p2, 'A headline.', 'Plan: none is stripped');
	ok(!defined $plan2, 'Plan: none is no plan');
}

# ------------------------------------------------------- the proposal validation
{
	local *subs::clothesline_anticipatory_apps = sub {
		return [ { app => 'coffee' }, { app => 'water' }, { app => 'sleep' } ];
	};
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	my $briefing = { week => [
		{ key => '2026-12-12', phases => [
			{ key => 'w0', apps => [ 'coffee', 'water' ] },
			{ key => 'w2', apps => [ 'sleep' ] },
		] },
	] };
	my $p = &subs::clothesline_evaluation_proposal({
		days => {
			'2026-12-12' => { apps => [ 'coffee', 'bogus', 'sleep', 'coffee' ], sections => { sleep => 'w2', coffee => 'w0' } },
			'2026-12-99' => { apps => [ 'coffee' ] },
		},
		note => 'keep the night late',
	}, $briefing);
	ok($p, 'a valid plan becomes a proposal');
	is_deeply($p->{'days'}{'2026-12-12'}{'apps'}, [ 'coffee', 'sleep' ], 'unknown apps are dropped and repeats collapse');
	is($p->{'days'}{'2026-12-12'}{'sections'}{'sleep'}, 'w2', 'a named section is kept');
	is($p->{'days'}{'2026-12-12'}{'sections'}{'coffee'}, 'w0', 'a named section is kept');
	ok(!exists $p->{'days'}{'2026-12-99'}, 'a day outside the briefing is dropped');
	is($p->{'days'}{'2026-12-12'}{'source'}, 'agent', 'the proposal is tagged agent');
	my $p2 = &subs::clothesline_evaluation_proposal({ days => { '2026-12-12' => { apps => [ 'water' ] } } }, $briefing);
	is($p2->{'days'}{'2026-12-12'}{'sections'}{'water'}, 'w0', 'an unnamed pill inherits its learned section');
	my $psay = &subs::clothesline_evaluation_proposal({ say => { coffee => 'include', sleep => 'exclude', bogus => 'include', water => 'nonsense' } }, $briefing);
	is_deeply($psay->{'say'}, { coffee => 'include', sleep => 'exclude' }, 'a say plan keeps the valid directions and drops the rest');
	my $ponly = &subs::clothesline_evaluation_proposal({ say => { water => 'include' } }, $briefing);
	ok($ponly && $ponly->{'say'}{'water'}, 'a say-only plan is a proposal');
	is_deeply($ponly->{'days'}, {}, 'with no curated days');
	$briefing->{'settings'} = { say => { coffee => 'include' } };
	my $pguard = &subs::clothesline_evaluation_proposal({ say => { coffee => 'exclude', water => 'include' } }, $briefing);
	is_deeply($pguard->{'say'}, { water => 'include' }, 'a say the person set by hand is not proposed against');
	delete $briefing->{'settings'};
}

# ---------------------------------------------------------- applying a proposal
{
	my %saved;
	local *subs::clothesline_anticipatory_settings = sub {
		return { days => {
			'2026-12-12' => { apps => [ 'coffee' ], source => 'person' },
			'2026-12-13' => { apps => [ 'coffee' ], source => 'agent' },
		} };
	};
	local *subs::clothesline_house_day = sub { return ( '2026-12-12', 9, 0 ) };
	local *subs::clothesline_anticipatory_apps = sub {
		return [ { app => 'coffee' }, { app => 'water' } ];
	};
	local *subs::clothesline_anticipatory_save = sub { my ($p) = @_; %saved = %$p; return 1; };
	local *subs::hang_to_dry = sub { return 0 };
	local *subs::setting_setter = sub { return 1 };
	my $ok = &subs::clothesline_proposal_apply({ days => {
		'2026-12-12' => { apps => [ 'water' ] },
		'2026-12-13' => { apps => [ 'water' ] },
		'2026-12-11' => { apps => [ 'water' ] },
	} });
	is($ok, 1, 'the proposal applies');
	ok(!exists $saved{'days'}{'2026-12-12'}, 'a person day is not overwritten');
	ok(exists $saved{'days'}{'2026-12-13'}, 'an agent day is replaced');
	ok(!exists $saved{'days'}{'2026-12-11'}, 'a past day is skipped');
	is($saved{'days'}{'2026-12-13'}{'source'}, 'agent', 'the applied day stays agent');
}

# ------------------------------------------------- applying an include/exclude
{
	my %writes;
	local *subs::clothesline_anticipatory_settings = sub { return { days => {} } };
	local *subs::clothesline_house_day = sub { return ( '2026-12-12', 9, 0 ) };
	local *subs::clothesline_anticipatory_apps = sub { return [ { app => 'coffee' }, { app => 'water' } ] };
	local *subs::clothesline_anticipatory_save = sub { return 1 };
	local *subs::hang_to_dry = sub { return 0 };
	local *subs::clothesline_app_setting = sub {
		my ($app) = @_;
		return encode_json({ anticipatory => 'default' }) if $app eq 'coffee';
		return encode_json({ anticipatory => 'exclude' }) if $app eq 'water';
		return '';
	};
	local *subs::setting_setter = sub {
		my ($args) = @_;
		$writes{ $args->{'app'} . '/' . $args->{'setting'} } = $args->{'value'};
		return 1;
	};
	my $ok = &subs::clothesline_proposal_apply({ days => {}, say => { coffee => 'include', water => 'include' } });
	is($ok, 1, 'a say-only proposal applies');
	like($writes{'coffee/clothesline'} // '', qr/"anticipatory":"include"/, 'a default app takes the agent say');
	ok(!exists $writes{'water/clothesline'}, 'a hand-set app keeps its own say');
}

# ---------------------------------------------------------- auto-apply on a run
{
	my ($applied, $stored);
	local *subs::rightNow = sub { return 1_800_000_000_000 };
	local *subs::clock_zone_text = sub { return '9:00pm EST' };
	local *subs::clock_zone_house = sub { return 'America/New_York' };
	local *subs::clothesline_evaluation_briefing = sub { return { now => { hour => 21 } } };
	local *subs::settings_grabber = sub { return { eval_assistant => 'test-model' } };
	local *subs::setting_grabber = sub {
		my ($args) = @_;
		return 'full' if ($args->{'app'} // '') eq '__clothesline' && ($args->{'setting'} // '') eq 'evaluation_depth';
		return '';
	};
	local *subs::evaluation_agent_ready = sub { return 1 };
	local *subs::ai_role_thinking_effective = sub { return undef };
	local *subs::evaluation_model_call_role = sub {
		return ( "The night drifted.\n\nShape: ok.\nDrift: sleep at 9.\nPredictions: watch.\nPlan: {\"days\":{\"2026-12-12\":{\"apps\":[\"sleep\"]}}}", undef );
	};
	local *subs::db_query = sub { return FakeRows->new([]) };
	local *subs::evaluation_report_for = sub { return {} };
	local *subs::evaluation_report_pieces = sub { return { headline => 'The night drifted.', chunks => [] } };
	local *subs::evaluation_headline_list = sub { return [] };
	local *subs::cache_set = sub { return 1 };
	local *subs::clothesline_evaluation_proposal = sub {
		return { days => { '2026-12-12' => { apps => [ 'sleep' ], source => 'agent' } }, say => { coffee => 'include' } };
	};
	local *subs::clothesline_anticipatory_settings = sub { return { evaluation_auto => 1 } };
	local *subs::clothesline_proposal_apply = sub { $applied = 1; return 1 };
	local *subs::setting_setter = sub {
		my ($args) = @_;
		$stored = $args if ($args->{'setting'} // '') eq 'clothesline_proposal';
		return 1;
	};
	my $report = &subs::clothesline_evaluation_agent();
	ok($stored, 'the proposal is banked');
	ok($applied, 'the automatic apply runs when it is on');
	is($report->{'applied'}, 1, 'the report records the apply');
	is($report->{'proposal'}{'days'}[0], '2026-12-12', 'the report names the proposed day');
	is($report->{'proposal'}{'say'}{'coffee'}, 'include', 'the report names the head change');
	unlike($report->{'text'}, qr/Plan:/, 'the plan line is not in the prose');
}

done_testing();
