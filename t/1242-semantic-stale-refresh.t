# tests-for: lib/JawnOS/Domain/SemanticIndex.pm lib/JawnOS/Controller/manager_configure4.pm lib/JawnOS/Routes/manager_configure4.pm scripts/semantic_index.pl
# covers:    the slow-loop stale refresh: a stale index rebuilds with reason
#            'stale' when the cadence is not due, the report's attempt marker
#            holds it to one try per cooldown, a current index does not run, and
#            a bare CLI build keeps the current index's backend and model.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);

my $root = "$FindBin::Bin/..";
require "$root/lib/JawnOS/Domain/SemanticIndex.pm";
require "$root/lib/JawnOS/Controller/manager_configure4.pm";

my $cooldown = 5 * 60 * 1000;
my $real_semantic_index_run = \&subs::semantic_index_run;

my $now = 1_700_000_000_000;
my %stub = (due => 0, stale => 1, enabled => 1, cadence => 'daily');
my @runs;
my @stale_args;
my $report = {};

local *subs::rightNow = sub { return $now };
local *subs::semantic_index_due = sub { return $stub{'due'} ? 1 : 0 };
local *subs::semantic_index_enabled = sub { return $stub{'enabled'} ? 1 : 0 };
local *subs::semantic_index_cadence = sub { return $stub{'cadence'} };
local *subs::ai_house_me = sub { return 'testhouse' };
my %cache;
local *subs::cache_get = sub {
	my ($where) = @_;
	my $key = ($where->{'context'} // '') . '|' . ($where->{'subcontext'} // '');
	return $cache{$key};
};
local *subs::cache_set = sub {
	my ($where, $data) = @_;
	my $key = ($where->{'context'} // '') . '|' . ($where->{'subcontext'} // '');
	$cache{$key} = { %{ ref $data eq 'HASH' ? $data : {} } };
	return 1;
};
local *subs::cache_delete = sub {
	my ($where) = @_;
	my $key = ($where->{'context'} // '') . '|' . ($where->{'subcontext'} // '');
	delete $cache{$key};
	return 1;
};
local *subs::semantic_index_report = sub { return $report };
local *subs::semantic_index_stale = sub {
	my ($opt) = @_;
	push @stale_args, $opt;
	return $stub{'stale'} ? 1 : 0;
};
local *subs::semantic_index_run = sub {
	my ($opt) = @_;
	push @runs, ($opt->{'reason'} // '');
	$report = { at => $now, attempt => $now, ok => 1 };
	return 1;
};

# A missing index is stale with no banked attempt, so the first tick builds it.
is(&subs::semantic_index_tick(), 1, 'a stale index builds when the cadence is not due');
is(scalar @runs, 1, 'exactly one run');
is($runs[0], 'stale', 'it runs for the stale reason, not the schedule');
ok(@stale_args && $stale_args[0]{'learned'}, 'the stale check folds the learned turns in');

# The report now carries the attempt, so the next tick (a minute later) waits.
$now += 60 * 1000;
is(&subs::semantic_index_tick(), 0, 'the cooldown stops a second run');
is(scalar @runs, 1, 'no second run inside the cooldown');

# One millisecond before the cooldown still waits; at the cooldown it may run.
$now += $cooldown - 60 * 1000 - 1;
is(&subs::semantic_index_tick(), 0, 'still inside the cooldown');
is(scalar @runs, 1, 'still one run');
$now += 1;
is(&subs::semantic_index_tick(), 1, 'the stale rebuild retries after the cooldown');
is(scalar @runs, 2, 'the retry is the second run');
is($runs[1], 'stale', 'and still names the stale reason');

# A current index does not build just because the cooldown lapsed.
$stub{'stale'} = 0;
$now += $cooldown;
is(&subs::semantic_index_tick(), 0, 'a current index does not run');
is(scalar @runs, 2, 'no run for a current index');

# The cadence still wins when it is due.
$stub{'due'} = 1;
is(&subs::semantic_index_tick(), 1, 'a due cadence runs');
is($runs[-1], 'schedule', 'with the schedule reason');
is(scalar @runs, 3, 'the schedule run is recorded');

# Off (either switch) leaves the stale rebuild to the button.
$stub{'due'} = 0;
$stub{'stale'} = 1;
$stub{'enabled'} = 0;
is(&subs::semantic_index_tick(), 0, 'the Butler switch off pauses the stale refresh');
$stub{'enabled'} = 1;
$stub{'cadence'} = 'off';
is(&subs::semantic_index_tick(), 0, 'cadence off leaves the stale refresh to the button');
is(scalar @runs, 3, 'neither off path ran the build');

# A queued Run now is taken before the cadence and stale checks, even with the
# Butler switch off: the button must still work when the schedule is paused.
{
	$stub{'due'} = 0;
	$stub{'cadence'} = 'daily';
	$stub{'stale'} = 1;
	$stub{'enabled'} = 0;
	subs::semantic_index_requested_store('button');
	ok(subs::semantic_index_requested_peek()->{'at'}, 'the button request is held');
	my $before = scalar @runs;
	is(subs::semantic_index_tick(), 1, 'the tick takes the queued request');
	is(scalar @runs, $before + 1, 'and runs once');
	is($runs[-1], 'button', 'with the button reason');
	ok(!%{ subs::semantic_index_requested_peek() }, 'and the request is taken');
	$stub{'enabled'} = 1;
}

# The running marker is what the card shows while the build is in flight.
{
	subs::semantic_index_mark_running('button');
	ok(subs::semantic_index_running()->{'at'}, 'the running marker is visible');
	subs::semantic_index_clear_running();
	ok(!%{ subs::semantic_index_running() }, 'and clears when the build ends');
}

# The CLI's bare build keeps the current index's kind.
require "$root/scripts/semantic_index.pl";

my ($backend, $model) = main::_inherit_index_kind(
	{ backend => 'ollama', model => 'nomic-embed-text' }, undef, undef);
is($backend, 'ollama', 'a bare build keeps the model backend');
is($model, 'nomic-embed-text', 'and its model');

($backend, $model) = main::_inherit_index_kind(
	{ backend => 'ollama', model => 'nomic-embed-text' }, 'hashed', undef);
is($backend, 'hashed', 'an explicit --index-backend hashed forces hashed');

($backend, $model) = main::_inherit_index_kind(
	{ backend => 'ollama', model => 'old-model' }, undef, 'new-model');
is($model, 'new-model', 'an explicit --model wins over the current model');
is($backend, 'ollama', 'while the backend still follows the index');

($backend, $model) = main::_inherit_index_kind(undef, undef, undef);
ok(!defined $backend, 'no current index leaves the build backend unset');
ok(!defined $model, 'and the model unset');

# And the build path passes the inherited kind on.
{
	my $captured;
	local *subs::semantic_load = sub { return { backend => 'ollama', model => 'nomic-embed-text' } };
	local *subs::semantic_build = sub {
		my ($opt) = @_;
		$captured = $opt;
		return { ok => 1, count => 1, dim => 3, path => 'test', bytes => 100, pdl => 0,
			backend => $opt->{'backend'}, model => $opt->{'model'} };
	};
	my $out = '';
	open my $fh, '>', \$out or die "capture: $!";
	my $old = select($fh);
	my $result = main::_build_index();
	select($old);
	close $fh;
	ok($result->{'ok'}, 'a bare build runs');
	is($captured->{'backend'}, 'ollama', 'and receives the current backend');
	is($captured->{'model'}, 'nomic-embed-text', 'and the current model');
	is($captured->{'learned'}, 1, 'and folds the learned turns in');
}

# A version bump must not silently downgrade a model index. semantic_load
# ignores an older-version file, so the build chooses its kind from the file
# itself.
{
	my ($fh, $file) = tempfile(SUFFIX => '.json');
	print {$fh} '{"version":2,"backend":"ollama","model":"nomic-embed-text"}';
	close $fh;

	my $kind = main::_read_index_kind($file);
	is($kind->{'backend'}, 'ollama', 'an older-version file still names its backend');
	is($kind->{'model'}, 'nomic-embed-text', 'and its model');

	my $captured;
	local *subs::semantic_index_run = $real_semantic_index_run;
	local *subs::semantic_load = sub { return undef };
	local *subs::semantic_index_path = sub { return $file };
	local *subs::semantic_index_report = sub { return {} };
	local *subs::semantic_index_batch = sub { return 32 };
	local *subs::semantic_index_timeout = sub { return 300 };
	local *subs::semantic_index_learned_count = sub { return 0 };
	local *subs::semantic_index_bank = sub { return 1 };
	local *subs::semantic_build = sub {
		my ($opt) = @_;
		$captured = $opt;
		return { ok => 1, count => 1, dim => 3, backend => $opt->{'backend'}, model => $opt->{'model'} };
	};
	ok(subs::semantic_index_run({ reason => 'stale' }), 'the stale run completes');
	is($captured->{'backend'}, 'ollama', 'and keeps the model backend across a version bump');
	is($captured->{'model'}, 'nomic-embed-text', 'and its model');
}

# The Run now route queues and returns; the status route reports the state the
# card polls, so a page reload still sees a queued or running build.
{
	package StatusCtl;
	sub new { return bless {}, shift }
	sub render { my ($self, %args) = @_; $self->{'json'} = $args{'json'}; return 1 }
}
{
	local *subs::semantic_index_running = sub { return {} };
	local *subs::semantic_index_requested_store = sub { return 1 };
	my $c = StatusCtl->new;
	Manager::action_19404($c);
	ok($c->{'json'}{'queued'}, 'Run now queues the rebuild');
}
{
	local *subs::semantic_index_report = sub {
		return { at => 10, count => 325, learned => 43, seconds => 12,
			backend => 'ollama', model => 'nomic-embed-text', stale => 0 };
	};
	local *subs::semantic_index_running = sub { return { at => 20 } };
	local *subs::semantic_index_requested_peek = sub { return {} };
	my $c = StatusCtl->new;
	Manager::action_19405($c);
	ok($c->{'json'}{'running'}, 'the status reports a running rebuild');
	is($c->{'json'}{'count'}, 325, 'and the last finished count');
}

done_testing();
