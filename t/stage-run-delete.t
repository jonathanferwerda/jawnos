# tests-for: lib/JawnOS/Stage/Store.pm lib/JawnOS/Controller/manager_stage.pm public/js/manager/stage/01_results.js perl/help/topics_apps.pl docs/stage-roadmap.md
# covers:    Stage run delete and retention - a run can be deleted by uuid with
#            a durable single tombstone (idempotent, and another machine's run
#            is refused), the newest runs follow the bounded stage run_keep
#            setting (1-200, default 20), and the page's Delete run control and
#            delete route carry it.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use JawnOS::Stage::Store ();

my $root = "$FindBin::Bin/..";
sub slurp { my $text = read_file("$root/$_[0]"); return defined $text ? $text : ''; }

subs::preload($_) for qw(
	ui format_name unformat_name sound_house_level
	setting_grabber setting_setter rightNow signatorial_designer access_app_for_path
	db_query db_insert db_update db_delete random_string_creator tombstone_writer
);

local *subs::signatorial_designer = sub { return 'stage-run-delete-machine' };

my $machine = JawnOS::Stage::Store::stage_store_machine();
is($machine, 'stage-run-delete-machine', 'the fixture names this machine');

is(JawnOS::Stage::Store::stage_run_keep(), 20, 'the default run retention is 20');
for my $bad (0, 201, 'abc', '-1', undef) {
	my $refused = JawnOS::Stage::Store::stage_run_keep_set($bad);
	ok(!$refused->{'ok'}, "run retention $bad is refused");
}
is(JawnOS::Stage::Store::stage_run_keep(), 20, 'a refused value leaves the default');
my $narrow = JawnOS::Stage::Store::stage_run_keep_set(3);
ok($narrow->{'ok'}, 'run retention 3 is accepted');
is($narrow->{'value'}, 3, 'and the answer names the saved count');
is(JawnOS::Stage::Store::stage_run_keep(), 3, 'the store reads the saved count');

# --- the newest runs follow the setting --------------------------------------
my @run_uuids;
for my $index (1 .. 5) {
	my $run = {
		scene   => "run_$index",
		started => '' . (1_800_000_000_000 + $index * 1000),
		ok      => 1,
	};
	my $saved = JawnOS::Stage::Store::stage_run_save($run);
	ok($saved->{'ok'}, "run $index saves");
	ok(length $run->{'uuid'}, "run $index is given its uuid");
	push @run_uuids, $run->{'uuid'};
}
my $runs = JawnOS::Stage::Store::stage_run_list();
is(scalar @{$runs}, 3, 'five runs are capped by the setting to three');
is($runs->[0]->{'scene'}, 'run_5', 'the newest run is first');
is($runs->[-1]->{'scene'}, 'run_3', 'and the oldest beyond the count is gone');
ok(length($runs->[0]->{'uuid'} // ''), 'a listed run carries the uuid a delete needs');

# --- delete one run with a tombstone -----------------------------------------
my $target = $runs->[0]->{'uuid'};
my $deleted = JawnOS::Stage::Store::stage_run_delete({ uuid => $target });
ok($deleted->{'ok'}, 'a run delete answers ok');
is($deleted->{'deleted'}, 1, 'and reports the row deleted');
is($deleted->{'count'}, 2, 'the remaining count drops to two');
my $tomb = subs::db_query(
	"select 1 from sync_log where tbl = 'stage_run' and uuid = ? and coalesce(scope, '') = 'single'",
	$target,
)->hash;
ok($tomb, 'the delete wrote a single tombstone for the run');
my $again = JawnOS::Stage::Store::stage_run_delete({ uuid => $target });
ok($again->{'ok'}, 'a second delete is idempotent');
is($again->{'deleted'}, 0, 'and deletes nothing more');
ok($again->{'already'}, 'marking it already gone');
my $unknown = JawnOS::Stage::Store::stage_run_delete({ uuid => 'no-such-run' });
ok(!$unknown->{'ok'}, 'an unknown run uuid is refused');

# A run owned by another machine is not this machine's to delete.
subs::db_insert('stage_run', {
	uuid        => 'other-machine-run',
	scene       => 'elsewhere',
	machine     => 'another-machine',
	started     => '1800000000000',
	ok          => 1,
	server_time => '1800000000000',
	ost         => '1800000000000',
});
my $foreign = JawnOS::Stage::Store::stage_run_delete({ uuid => 'other-machine-run' });
ok(!$foreign->{'ok'}, 'another machine run is refused');
like($foreign->{'error'} // '', qr/another machine/, 'and says why');
my $still = subs::db_query("select 1 from stage_run where uuid = 'other-machine-run'")->hash;
ok($still, 'the other machine row is untouched');

# --- the cross-machine run view ----------------------------------------------
{
	my $view = JawnOS::Stage::Store::stage_run_view();
	ok($view->{'ok'}, 'the run view answers ok');
	is($view->{'local'}, 'stage-run-delete-machine', 'it names this machine');
	is($view->{'machine'}, 'all', 'and lists every machine by default');
	ok((grep { $_ eq 'another-machine' } @{ $view->{'machines'} }),
		'a peer machine from a synced run is named');
	is($view->{'machines'}[0], 'stage-run-delete-machine', 'this machine comes first');
	is($view->{'counts'}{'another-machine'}, 1, 'the peer count is one');
	is($view->{'counts'}{'stage-run-delete-machine'}, 2, 'the local count leaves the tombstoned run out');
	is($view->{'total'}, 3, 'three runs are listed across machines');
	ok((grep { ($_->{'scene'} // '') eq 'elsewhere' } @{ $view->{'runs'} }),
		'the peer run is in the view');
	is($view->{'runs'}[0]{'scene'}, 'run_4', 'the newest local run comes first');
	is($view->{'runs'}[0]{'machine'}, 'stage-run-delete-machine', 'a run names its machine in the view');

	my $peer = JawnOS::Stage::Store::stage_run_view({ machine => 'another-machine' });
	is($peer->{'total'}, 1, 'a machine filter narrows to that machine');
	is($peer->{'runs'}[0]{'scene'}, 'elsewhere', 'and returns its run');
	is($peer->{'runs'}[0]{'machine'}, 'another-machine', 'still naming the machine');
	my $local = JawnOS::Stage::Store::stage_run_view({ machine => 'stage-run-delete-machine' });
	is($local->{'total'}, 2, 'a local machine filter returns only local runs');
	is(scalar(grep { ($_->{'scene'} // '') eq 'elsewhere' } @{ $local->{'runs'} }), 0,
		'and leaves the peer run out');
	my $one = JawnOS::Stage::Store::stage_run_view({ limit => 1 });
	is($one->{'total'}, 3, 'a limit keeps the whole total');
	is($one->{'shown'}, 1, 'and shows only one run');
	is($one->{'runs'}[0]{'scene'}, 'run_4', 'the newest run is shown');
	my $capped = JawnOS::Stage::Store::stage_run_view({ limit => 500 });
	is($capped->{'limit'}, 200, 'a limit above 200 is capped');
}

# --- the route, control and help carry it ------------------------------------
like(slurp('lib/JawnOS/Controller/manager_stage.pm'),
	qr/\$kind eq 'run'[\s\S]*stage_run_delete/,
	'the stage delete route handles kind run');
like(slurp('lib/JawnOS/Controller/manager_stage.pm'),
	qr/sub action_53126[\s\S]*stage_run_view/,
	'the runs route reads the cross-machine view');
like(slurp('lib/JawnOS/Routes/manager_stage.pm'),
	qr{53126.*'/manager/stage/runs'},
	'and the route row names /manager/stage/runs');
like(slurp('public/js/manager/stage/01_results.js'),
	qr/stage_run_delete/,
	'the result panel offers Delete run');
like(slurp('public/js/manager/stage/01_results.js'),
	qr/data: \{ kind: 'run', uuid: uuid/,
	'and posts the run delete to the route');
my $help = slurp('perl/help/topics_apps.pl');
like($help, qr/'Delete run'/, 'the Stage help topic names Delete run');
like($help, qr/run_keep setting from 1 to 200/, 'and states the retention setting');
like(slurp('docs/stage-roadmap.md'), qr/\[x\] \*\*5\. Run delete\/retention/,
	'the roadmap marks run delete and retention done');

done_testing();
