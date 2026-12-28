#!/usr/bin/perl
# tests-for: scripts/agent_timing_audit.pl
# covers:    the read-only agent timing baseline audit - landed tickets' task
#            records (claim paths, original_at, survey totals, wall/land times,
#            model speed), landed events without a ticket, per-path-class and
#            size buckets, code-index chunk/line sizing with file-line fallback,
#            ai_spend tokens-per-second per provider/model, the --days filter
#            (including 0 for all), and graceful output when the DB or index is
#            missing.

use strict;
use warnings;

use Cwd qw(abs_path);
use DBI;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use JSON::PP ();
use POSIX qw(strftime);
use Symbol qw(gensym);
use Test::More;

my $repo = abs_path("$FindBin::Bin/..");
my $script = "$repo/scripts/agent_timing_audit.pl";
ok(-f $script, 'the audit script exists');

sub sh {
	my @cmd = @_;
	delete local @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, @cmd);
	close $in;
	local $/;
	my $o = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $o, $e);
}

sub write_file {
	my ($path, $text) = @_;
	open(my $fh, '>', $path) or die "open $path: $!";
	print $fh $text;
	close $fh or die "close $path: $!";
}

sub write_json {
	my ($path, $value) = @_;
	write_file($path, JSON::PP->new->canonical->encode($value) . "\n");
}

my $tmp = tempdir(CLEANUP => 1);
my $root = "$tmp/root";
my $queue = "$tmp/queue";
my $db = "$tmp/audit.db";
my $index = "$tmp/code_index.db";
make_path("$root/scripts", "$root/t", "$root/lib/JawnOS/Domain", "$root/docs", $queue);

write_file("$root/scripts/foo.pl", "sub foo {\n" . ('# line' . "\n") x 9 . "}\n");
write_file("$root/t/foo.t", "ok 1;\nok 2;\nok 3;\nok 4;\n");
write_file("$root/lib/JawnOS/Domain/Thing.pm", "package Thing;\n1;\n2;\n3;\n4;\n5;\n");
write_file("$root/docs/thing.md", "doc\nline\nlast\n");

{
	my $idb = DBI->connect("dbi:SQLite:dbname=$index", '', '', { RaiseError => 1, PrintError => 0 });
	$idb->do('create table chunk (id text, path text, start int, "end" int)');
	$idb->do('insert into chunk (id, path, start, "end") values (?,?,?,?)',
		undef, 'c1', 'scripts/foo.pl', 1, 10);
	$idb->disconnect;
}

{
	my $now = int(time());
	my $minute = strftime('%Y-%m-%d %H:%M', localtime($now));
	my $sdb = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
	$sdb->do('create table ai_spend (provider text, model text, minute text, tokens_out integer, ms integer)');
	my $ins = $sdb->prepare('insert into ai_spend (provider, model, minute, tokens_out, ms) values (?,?,?,?,?)');
	for my $row ([ 'p1', 'm1', 500, 5000 ], [ 'p1', 'm1', 250, 2500 ], [ 'p2', 'm2', 100, 2000 ]) {
		$ins->execute($row->[0], $row->[1], $minute, $row->[2], $row->[3]);
	}
	$ins->finish;
	$sdb->disconnect;
}

my $now = int(time());
my $old = $now - 90 * 86400;

write_json("$queue/00000001.json", {
	id => '00000001', branch => 'agent/one', state => 'landed', finished_at => $now,
	task => {
		scope => 'scope-one', original_at => $now - 900, claim_started => $now - 600,
		claim_paths => [ 'scripts/foo.pl', 't/foo.t' ],
		survey_turns => 8, survey_minutes => 6.5, survey_topups => 0, survey_intent => 'build',
		wall_s => 900, claim_wall_s => 600, wait_s => 20, land_s => 30,
		speed => { model => 'm1', provider => 'p1', tokens_in => 1000, tokens_out => 500,
			model_ms => 5000, tokens_per_second => 100 },
	},
});
write_json("$queue/00000002.json", {
	id => '00000002', branch => 'agent/two', state => 'landed', finished_at => $now,
	task => {
		claim_started => $now - 300,
		claim_paths => [ 'lib/JawnOS/Domain/Thing.pm' ],
		survey_turns => 3, survey_minutes => 2,
		wall_s => 300, claim_wall_s => 280, wait_s => 5, land_s => 10,
		speed => { model => 'm2', provider => 'p2', tokens_out => 200,
			model_ms => 4000, tokens_per_second => 50 },
	},
});
write_json("$queue/00000003.json", {
	id => '00000003', branch => 'agent/three', state => 'landed', finished_at => $now,
});
write_json("$queue/00000004.json", {
	id => '00000004', branch => 'agent/four', state => 'refused', finished_at => $now,
	task => { survey_minutes => 99, wall_s => 999, claim_paths => [ 'scripts/foo.pl' ] },
});
write_json("$queue/00000006.json", {
	id => '00000006', branch => 'agent/old', state => 'landed', finished_at => $old,
	task => {
		landed_at => $old, claim_paths => [ 'scripts/old.pl' ],
		survey_minutes => 1, survey_turns => 1, wall_s => 100, claim_wall_s => 90,
	},
});
{
	my $event = {
		event => 'landed', id => '00000005', branch => 'agent/event', at => $now,
		task => {
			landed_at => $now, claim_paths => [ 'docs/thing.md' ],
			survey_turns => 2, survey_minutes => 1, wall_s => 60, claim_wall_s => 50,
			speed => { model => 'm3', provider => 'p3', tokens_out => 50,
				model_ms => 2000, tokens_per_second => 25 },
		},
	};
	write_file("$queue/land.jsonl", JSON::PP->new->canonical->encode($event) . "\n");
}

my @cmd = ($^X, $script, '--root', $root, '--queue', $queue, '--db', $db,
	'--index', $index, '--days', '30', '--json');
my ($rc, $out, $err) = sh(@cmd);
is($rc, 0, 'the audit exits 0') or diag("stderr: $err");
my $j = eval { JSON::PP->new->decode($out) } || {};
is(ref $j, 'HASH', 'it prints one JSON object');

is($j->{'tasks'}, 3, 'three timed tasks: two tickets and one event-only');
is($j->{'landed_tickets'}, 3, 'three landed tickets in range (refused and old ignored)');
is($j->{'without_timing'}, 1, 'a landed ticket with no timing record is counted separately');
is($j->{'event_only'}, 1, 'a landed event with no ticket file is included');
ok($j->{'index'}{'available'}, 'the code index is used when present');
is($j->{'overall'}{'wall_s'}{'n'}, 3, 'wall_s counts every timed task');
is($j->{'overall'}{'wall_s'}{'p50'}, 300, 'median wall_s is 300 s');
is($j->{'overall'}{'survey_minutes'}{'p50'}, 2, 'median survey_minutes is 2');
is($j->{'overall'}{'survey_turns'}{'p50'}, 3, 'median survey_turns is 3');
is($j->{'overall'}{'files'}{'p50'}, 1, 'median claimed files is 1');
is($j->{'overall'}{'tokens_per_second'}{'n'}, 3, 'task speed records are counted');
is($j->{'overall'}{'tokens_per_second'}{'p50'}, 50, 'median task tokens/s is 50');

is($j->{'path_classes'}{'scripts'}{'tasks'}, 1, 'scripts class counts its task');
is($j->{'path_classes'}{'tests'}{'tasks'}, 1, 'tests class counts its task');
is($j->{'path_classes'}{'domain'}{'tasks'}, 1, 'domain class counts its task');
is($j->{'path_classes'}{'docs'}{'tasks'}, 1, 'docs class counts its task');
is($j->{'path_classes'}{'scripts'}{'wall_s'}{'p50'}, 900, 'scripts class carries the task wall time');
is($j->{'path_classes'}{'scripts'}{'files'}{'p50'}, 1, 'scripts class counts only its own file');

is($j->{'file_buckets'}{'1'}{'tasks'}, 2, 'two single-file tasks');
is($j->{'file_buckets'}{'2-3'}{'tasks'}, 1, 'one two-file task');
is($j->{'line_buckets'}{'<=200'}{'tasks'}, 3, 'all three tasks size in the <=200 lines bucket');
is($j->{'chunk_buckets'}{'<=5'}{'tasks'}, 1, 'the indexed task is in the <=5 chunks bucket');
is($j->{'chunk_buckets'}{'unknown'}{'tasks'}, 2, 'unindexed paths leave chunks unknown');

is($j->{'task_models'}{'p1/m1'}{'tasks'}, 1, 'task model speed is grouped by provider/model');
is($j->{'task_models'}{'p1/m1'}{'tokens_per_second'}{'p50'}, 100, 'p1/m1 task tokens/s is 100');
is($j->{'task_models'}{'p3/m3'}{'tokens_per_second'}{'p50'}, 25, 'event-only task speed is included');

ok($j->{'spend'}{'available'}, 'ai_spend is read when present');
is($j->{'spend'}{'models'}{'p1/m1'}{'calls'}, 2, 'p1/m1 has two spend calls');
is($j->{'spend'}{'models'}{'p1/m1'}{'tokens_out'}, 750, 'with 750 output tokens');
is($j->{'spend'}{'models'}{'p1/m1'}{'tokens_per_second'}, 100, '750 tokens over 7.5 s is 100 tok/s');
is($j->{'spend'}{'models'}{'p2/m2'}{'tokens_per_second'}, 50, 'p2/m2 is 50 tok/s');
is($j->{'spend'}{'tokens_out'}, 850, 'the spend total sums the models');
is($j->{'spend'}{'tokens_per_second'}, 89.5, 'overall spend speed rounds to 89.5 tok/s');

($rc, $out, $err) = sh($^X, $script, '--root', $root, '--queue', $queue,
	'--db', $db, '--index', $index, '--days', '30');
is($rc, 0, 'the human report exits 0') or diag("stderr: $err");
like($out, qr/agent timing baseline: 3 task\(s\) over 30 day\(s\)/, 'the human report names the task count and window');
like($out, qr/wall_s: n=3 p50=300/, 'and the wall-time baseline');
like($out, qr/by path class:/, 'and the path classes');
like($out, qr/task model speed:/, 'and the task model speeds');
like($out, qr/ai_spend speed since/, 'and the spend ledger speed');
like($out, qr/p1\/m1\s+calls 2/, 'naming the model calls');

($rc, $out, $err) = sh($^X, $script, '--root', $root, '--queue', $queue,
	'--db', "$tmp/missing.db", '--index', "$tmp/missing.db", '--days', '30', '--json');
is($rc, 0, 'a missing database and index still answer') or diag("stderr: $err");
my $missing = eval { JSON::PP->new->decode($out) } || {};
is($missing->{'tasks'}, 3, 'the ticket timing is still reported');
ok(!$missing->{'spend'}{'available'}, 'the spend section says it was unavailable');
ok(!$missing->{'index'}{'available'}, 'the index section says it was unavailable');
is($missing->{'index'}{'note'}, 'index not found', 'and says why the index was not used');

($rc, $out, $err) = sh($^X, $script, '--root', $root, '--queue', $queue,
	'--db', $db, '--index', $index, '--days', '0', '--json');
is($rc, 0, '--days 0 exits 0') or diag("stderr: $err");
my $all = eval { JSON::PP->new->decode($out) } || {};
is($all->{'tasks'}, 4, '--days 0 includes the old landing');
is($all->{'landed_tickets'}, 4, 'and counts its landed ticket');

done_testing();
