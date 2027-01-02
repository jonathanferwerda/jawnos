#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Land.pm lib/JawnOS/Controller/manager_agent_tools.pm lib/JawnOS/Routes/manager_agent_tools.pm lib/JawnOS/Domain/Loader.pm templates/ide.html.ep public/js/manager/ide_land.js
# covers:    The landing queue card reads the ticket directory on the QA nightly machine: counts, live tickets, the last few finished ones, and a history drawer of 50 at a time capped at 1,000. A ticket's binary suite excerpt must never reach the snapshot, and an unchanged queue must not be read twice.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json decode_json);
use Encode ();
use Time::HiRes ();

# The module is a subs-domain file; the test supplies the two clock/home
# helpers the app's domain layer would already have loaded at runtime.
BEGIN {
	no warnings 'redefine';
	*subs::rightNow = sub { time * 1000 } unless defined &subs::rightNow;
	*subs::home = sub {
		my $path = shift;
		$path =~ s{^~}{$ENV{HOME} // ''};
		return $path;
	} unless defined &subs::home;
}

require JawnOS::Domain::Land;

my $queue = tempdir(CLEANUP => 1);
my $cache_dir = tempdir(CLEANUP => 1);
my $cache = "$cache_dir/land_queue.json";

sub write_ticket {
	my ($id, %extra) = @_;
	my %ticket = (
		id           => $id,
		branch       => "agent/$id",
		agent        => 'tester',
		box          => 'test',
		reason       => "reason $id",
		state        => 'queued',
		submitted_at => 1000,
		%extra,
	);
	my $raw = encode_json(\%ticket);
	# A real refusal keeps suite output in result.excerpt; put raw bytes there
	# to prove the snapshot never forwards it.
	$raw =~ s/"placeholder"/"\xEA\xD8mw\x87"/;
	open(my $fh, '>:raw', "$queue/$id.json") or die "write $queue/$id.json: $!";
	print $fh $raw;
	close $fh;
	return 1;
}

write_ticket('00000001', state => 'queued',    submitted_at => 1000, reason => 'first');
write_ticket('00000002', state => 'running',   submitted_at => 1100, started_at => 1200, pid => 4242, reason => 'second');
write_ticket('00000003', state => 'landed',    submitted_at => 900,  started_at => 950,  finished_at => 1050,
	result => { version => '0.1.7299' });
write_ticket('00000004', state => 'refused',   submitted_at => 800,  started_at => 850,  finished_at => 950,
	result => { excerpt => 'placeholder' }, reason => 'red suite');
write_ticket('00000005', state => 'superseded', submitted_at => 700, finished_at => 800);
write_ticket('00000006', state => 'blocked',   submitted_at => 600,  finished_at => 700);
for my $n (10 .. 69) {
	write_ticket(sprintf('%08d', $n), state => 'landed',
		submitted_at => 2000 + $n, started_at => 2100 + $n, finished_at => 2200 + $n);
}

my $snap = &subs::land_queue_build($queue);
ok($snap->{'ok'}, 'the snapshot builds');
ok($snap->{'generated_at'} > 1_000_000_000 && $snap->{'generated_at'} < 10_000_000_000,
  'generated_at is epoch seconds, not milliseconds');
is($snap->{'counts'}{'queued'}, 1, 'one queued ticket');
is($snap->{'counts'}{'running'}, 1, 'one running ticket');
is($snap->{'counts'}{'landed'}, 61, 'the landed history is counted');
is($snap->{'counts'}{'refused'}, 1, 'one refused ticket');
is($snap->{'counts'}{'superseded'}, 1, 'one superseded ticket');
is($snap->{'counts'}{'blocked'}, 1, 'one blocked ticket');
is($snap->{'total'}, 66, 'every ticket is in the history');

is(scalar @{ $snap->{'live'} }, 2, 'two live tickets');
is($snap->{'live'}[0]{'id'}, '00000001', 'the queue is ordered by submission');
is($snap->{'live'}[0]{'position'}, 1, 'the first live ticket is at position 1');
is($snap->{'live'}[1]{'position'}, 2, 'the running ticket is at position 2');
is($snap->{'live'}[1]{'pid'}, 4242, 'a running ticket keeps its pid');

ok(!exists $snap->{'history'}[0]{'result'}, 'no result is carried into the view');
ok(!exists $snap->{'history'}[0]{'excerpt'}, 'no excerpt is carried into the view');

my ($landed_version_row) = grep { $_->{'id'} eq '00000003' } @{ $snap->{'history'} };
ok($landed_version_row, 'the landed version ticket is in the history');
is($landed_version_row->{'version'}, '0.1.7299', 'a landed row carries the version its wave bumped to');
my ($unversioned_landed) = grep { $_->{'id'} eq '00000010' } @{ $snap->{'history'} };
ok($unversioned_landed && !exists $unversioned_landed->{'version'},
	'a landed ticket with no recorded version gets no version field');
my $encoded = eval { encode_json($snap) };
ok(defined $encoded && length $encoded, 'the snapshot encodes as valid JSON despite a binary excerpt')
	or diag($@);

my $page = &subs::land_queue_history($snap, limit => 50);
is(scalar @{ $page->{'history'} }, 50, 'history shows 50 at a time');
is($page->{'history_total'}, 66, 'history reports its total');
is($page->{'history_limit'}, 50, 'the page size is explicit');
is($page->{'history_offset'}, 0, 'the first page starts at zero');
is($page->{'history_next'}, 50, 'the next page starts at 50');

my $rest = &subs::land_queue_history($snap, offset => 50, limit => 50);
is(scalar @{ $rest->{'history'} }, 16, 'the last page holds the remainder');
ok(!defined $rest->{'history_next'}, 'there is no page after the last one');

my $capped = &subs::land_queue_history($snap, limit => 5000);
is($capped->{'history_limit'}, 1000, 'a request is capped at the 1,000 splice');
is(scalar @{ $capped->{'history'} }, 66, 'the splice still returns every ticket under 1,000');

my $window = &subs::land_queue_history($snap, start => 1000, end => 1100);
is($window->{'history_total'}, 1, 'a From/To range narrows by the ticket start time');
is($window->{'history'}[0]{'id'}, '00000001', 'the range keeps the ticket inside it');

my $clean = &subs::land_queue_text("\xEA\xD8mw\nline\x00");
ok(length $clean, 'a binary string becomes text');
my $bytes = eval { Encode::encode('UTF-8', $clean, Encode::FB_CROAK()) };
ok(defined $bytes, 'the cleaned text is valid UTF-8') or diag($@);
unlike($clean, qr/[\x00\n]/, 'controls and newlines are gone');

my $sig = &subs::land_queue_signature($snap);
write_ticket('00000070', state => 'queued', submitted_at => 3000);
my $sig2 = &subs::land_queue_signature(&subs::land_queue_build($queue));
isnt($sig, $sig2, 'the signature changes when a ticket arrives');

my $cached = &subs::land_queue_snapshot({ dir => $queue, cache => 1, cache_path => $cache });
ok(-e $cache, 'the snapshot is written to its cache');
my $read = &subs::land_queue_cache_read($cache);
is($read->{'signature'}, &subs::land_queue_signature($cached), 'the cache carries the signature');
ok($read->{'generated_at'} > 1_000_000_000 && $read->{'generated_at'} < 10_000_000_000,
  'the cache timestamp is epoch seconds');
is($read->{'snapshot'}{'counts'}{'queued'}, 2, 'the cache carries the snapshot');

my $again = &subs::land_queue_snapshot({ dir => $queue, cache => 1, cache_path => $cache });
is($again->{'counts'}{'queued'}, 2, 'an unchanged queue is reused from the cache');

sleep 1;
write_ticket('00000071', state => 'landed', submitted_at => 3100, finished_at => 3200);
my $moved = &subs::land_queue_snapshot({ dir => $queue, cache => 1, cache_path => $cache });
is($moved->{'counts'}{'landed'}, 62, 'a changed directory is read again');

# A summary request must not decode the megabyte cache. The sidecar written
# beside it carries the counts, live rows and recent rows only.
my ($queue_mtime) = (stat($queue))[9];
ok(-e "$cache.summary", 'a summary sidecar is written beside the cache');
my $summary = &subs::land_queue_summary_cached($cache, $queue, $queue_mtime);
ok(ref $summary eq 'HASH', 'the sidecar answers a summary');
is($summary->{'counts'}{'landed'}, 62, 'with the snapshot counts');
ok(!exists $summary->{'history'}, 'and no history');
is($summary->{'source'}, 'local', 'labelled local');

# Removing the full cache proves the summary path no longer depends on it.
unlink "$cache.summary" or die "unlink $cache.summary: $!";
my $seeded = &subs::land_queue_snapshot({ dir => $queue, cache => 1, cache_path => $cache });
is($seeded->{'counts'}{'landed'}, 62, 'the cached snapshot is still reused');
ok(-e "$cache.summary", 'a cache hit seeds the missing summary sidecar');

unlink $cache or die "unlink $cache: $!";
my $without_cache = &subs::land_queue_summary_cached($cache, $queue, $queue_mtime);
ok(ref $without_cache eq 'HASH', 'the sidecar still answers after the full cache is gone');
is($without_cache->{'counts'}{'landed'}, 62, 'with the same counts');
ok(!defined &subs::land_queue_summary_cached($cache, $queue, $queue_mtime + 1),
	'a moved directory mtime misses');
ok(!defined &subs::land_queue_summary_cached($cache, "$queue/other", $queue_mtime),
	'a different queue misses');
&subs::land_queue_summary_write({ %$moved, source => 'remote' }, $cache);
ok(!defined &subs::land_queue_summary_cached($cache, $queue, $queue_mtime),
	'a remote sidecar is not treated as a local summary');

# A summary cache miss builds a summary-only snapshot from the queue's index
# (counts, live rows, a recent window) instead of decoding every history
# ticket; the history drawer still rebuilds the full snapshot on its own ask.
my $q2 = tempdir(CLEANUP => 1);
my $c2 = "$cache_dir/q2_land_queue.json";
for my $n (1, 2) {
	my $id = sprintf('%08d', $n);
	open(my $fh, '>:raw', "$q2/$id.json") or die "write $q2/$id.json: $!";
	print $fh encode_json({ id => $id, branch => "agent/$id", state => 'landed',
		submitted_at => 100 + $n, started_at => 110 + $n, finished_at => 120 + $n });
	close $fh;
}
my @q2st = Time::HiRes::stat($q2);
my $q2m = @q2st ? sprintf('%.6f', $q2st[9]) : '0';
open(my $ix, '>:raw', "$q2.index") or die "write $q2.index: $!";
print $ix join("\n",
	join("\t", 'landq', '2', $q2m, 3),
	join("\t", '00000001', 'landed', 101, 'agent/1', 120, '', 111, 121),
	join("\t", '00000002', 'landed', 102, 'agent/2', 120, '', 112, 122),
	join("\t", '00000003', 'queued', 103, 'agent/3', 120, '', 0, 0),
), "\n";
close $ix;
my $s_only = &subs::land_queue_snapshot({ dir => $q2, cache => 1, cache_path => $c2, summary => 1 });
ok($s_only->{'ok'}, 'a summary cache miss builds a summary-only snapshot');
ok($s_only->{'summary_only'}, 'marked summary-only');
is($s_only->{'total'}, 3, 'the total is counted from the queue index');
is($s_only->{'counts'}{'queued'}, 1, 'the counts come from the index rows');
ok(!exists $s_only->{'history'}, 'no history rows are carried');
is(scalar @{ $s_only->{'recent'} || [] }, 2, 'the recent window comes from the index');
my $full = &subs::land_queue_snapshot({ dir => $q2, cache => 1, cache_path => $c2 });
ok(ref $full->{'history'} eq 'ARRAY', 'a history request rebuilds a full snapshot from the summary cache');
is(scalar @{ $full->{'history'} }, 2, 'with every ticket on disk');

# The authority pushes its shaped summary to machines whose IDE Land pane is
# open; the peer route stores it and nudges local tabs.
my $peer_cache = "$cache_dir/peer_land_queue.json";
my $peer_acc = &subs::land_queue_peer_accept(&subs::land_queue_summary($snap), 'sig-dev', $peer_cache);
is($peer_acc->{'ok'}, 1, 'a pushed landing summary is accepted');
my $peer_doc = &subs::land_queue_cache_read($peer_cache);
is($peer_doc->{'source'}, 'remote', 'and cached as a remote snapshot');
is($peer_doc->{'snapshot'}{'authority'}{'local'}, 0, 'with a remote authority so pid liveness stays the pushed answer');
ok(!exists $peer_doc->{'snapshot'}{'history'}, 'the pushed snapshot carries no ticket history');
my $peer_bad = &subs::land_queue_peer_accept({ ok => 1 }, 'sig-dev', $peer_cache);
is($peer_bad->{'ok'}, 0, 'a push without counts is refused');
my $targets_now = 1800000000000;
my $target_house = { workspaces => [ { id => 'desk-1', rosters => [
	{ signatorial => 'sig-land', updated => $targets_now - 1000, windows => [ { app => 'ide', section => 'land' } ] },
	{ signatorial => 'sig-claims', updated => $targets_now - 1000, windows => [ { app => 'ide', section => 'claims' } ] },
	{ signatorial => 'sig-files', updated => $targets_now - 1000, windows => [ { app => 'ide', section => 'files' } ] },
	{ signatorial => 'sig-old', updated => $targets_now - 20 * 60 * 1000, windows => [ { app => 'ide', section => 'land' } ] },
	{ signatorial => 'sig-self', updated => $targets_now - 1000, windows => [ { app => 'ide', section => 'land' } ] },
	{ signatorial => 'sig-hidden', updated => $targets_now - 1000, windows => [ { app => 'ide', section => 'land', visible => 'no' } ] },
	{ signatorial => 'sig-nosection', updated => $targets_now - 1000, windows => [ { app => 'ide', section => '' } ] },
] } ] };
is_deeply(&subs::land_queue_watch_targets(house => $target_house, self => 'sig-self', now => $targets_now), [ 'sig-land' ],
	'only fresh remote rosters with the IDE Land pane open are relay targets');

my $routes = read_file("$FindBin::Bin/../lib/JawnOS/Routes/manager_agent_tools.pm");
like($routes, qr/\[86208,\s*'get',\s*'\/manager\/agent_tools\/landing_queue',\s*'action_86208'\]/,
	'the landing queue route is registered');
like($routes, qr/\[86209,\s*'post',\s*'\/manager\/agent_tools\/landing_queue_peer',\s*'action_86209'\]/,
	'the landing queue peer push route is registered');
my $controller = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_agent_tools.pm");
like($controller, qr/land_queue_summary_cached/,
	'the summary route reads the sidecar before the full cache');
like($controller, qr/\$summary_only\s*\?\s*\{\s*cache\s*=>\s*1,\s*summary\s*=>\s*1\s*\}\s*:\s*\{\s*cache\s*=>\s*1,\s*history\s*=>\s*1\s*\}/s,
	'a summary cache miss builds a summary, not the full history');
like($controller, qr/sub action_86209\b/, 'the landing queue peer push action exists');
like($controller, qr/peer_verify/, 'the peer push action verifies the signed peer');
like($controller, qr/land_queue_peer_accept/, 'the peer push stores the summary snapshot');
like($controller, qr/land_queue_progress_frame/, 'the peer push shapes the running ticket progress');
like($controller, qr/Websocket::send\('tab', \$progress\)/, 'and sends a progress-only frame when only the counter moved');
like($controller, qr/land_queue => 'changed'/, 'nudging local tabs on a real queue change');
my $template = read_file("$FindBin::Bin/../templates/ide.html.ep");
my $board = read_file("$FindBin::Bin/../templates/apps/intelligence/claim_board.html.ep");
like($board, qr/id="landing_queue_live"/, 'the Land pane has a live list');
like($board, qr/id="landing_queue_history"/, 'the Land pane has a history drawer');
like($board, qr/id="ide_land"/, 'the landing queue lives in the Claims Land panel');
like($board, qr/data-claim-pill="land"/, 'the Claims pill row has a Land subpill');
like($board, qr/data-claim-panel="land"/, 'the Land panel sits beside the claim board');
like($board, qr/landing_queue_loading/, 'the Land live list starts with a loading row');
like($board, qr/ide_mode_loading_spinner/, 'and its spinner');
like($template, qr/include 'apps\/intelligence\/claim_board'/, 'the IDE Claims pane mounts the board and its Land subpill');
unlike($template, qr/data-mode="land"/, 'the IDE mode switch no longer has a separate Land button');
my $qa = read_file("$FindBin::Bin/../templates/configure/qa_panel.html.ep");
unlike($qa, qr/include 'configure\/landing_queue'/, 'Plat QA no longer includes the landing queue card');

# --- live progress: phase, attempts, and a coordinator pid that is gone ----
# A ticket left "running" by a dead coordinator must not read like work in
# flight: the row carries attempts, the wave phase the coordinator stamped,
# and pid_alive for the pid it names, re-checked when a summary is served.
my $kid = fork();
die "fork: $!" unless defined $kid;
if (!$kid) { exit 0; }
waitpid($kid, 0);
write_ticket('00000080', state => 'running', submitted_at => 4000, started_at => 4100,
	pid => $$, attempts => 3, result => { phase => 'suite', scope => 'full', tests => 42, done => 17 });
write_ticket('00000081', state => 'running', submitted_at => 4001, started_at => 4101,
	pid => $kid, attempts => 1, result => { phase => 'bogus', scope => 'weird', tests => 'x' });

my $live_snap = &subs::land_queue_build($queue);
my ($alive) = grep { $_->{'id'} eq '00000080' } @{ $live_snap->{'live'} };
my ($dead)  = grep { $_->{'id'} eq '00000081' } @{ $live_snap->{'live'} };
my ($wait)  = grep { $_->{'id'} eq '00000001' } @{ $live_snap->{'live'} };
ok($alive && $dead && $wait, 'the live-progress tickets are in the live list');
is($alive->{'pid_alive'}, 1, 'a running ticket on a live pid reads alive');
is($alive->{'phase'}, 'suite', 'its stamped suite phase is carried');
is($alive->{'scope'}, 'full', 'and the suite scope');
is($alive->{'tests'}, 42, 'and the suite size');
is($alive->{'tests_done'}, 17, 'and the ticket result\'s own finished-test count');
is($alive->{'attempts'}, 3, 'and its attempt count');
is($dead->{'pid_alive'}, 0, 'a running ticket on a reaped pid reads not alive (stale)');
ok(!exists $dead->{'phase'}, 'an unrecognised phase is dropped, not forwarded');
ok(!exists $dead->{'scope'}, 'an unrecognised scope is dropped');
ok(!exists $dead->{'tests'}, 'a non-numeric test count is dropped');
ok(!defined $wait->{'pid_alive'}, 'a queued ticket has no pid liveness to claim');

# The coordinator's progress sidecar (beside the queue, not inside it) overlays
# the running ticket's test counter; the websocket frame carries only that.
my $progress_path = $queue . '.progress';
open(my $pfh, '>:raw', $progress_path) or die "write $progress_path: $!";
print $pfh encode_json({ pid => $$, done => 23, total => 42, tickets => [ '00000080' ] });
close $pfh;
my $progress_snap = &subs::land_queue_build($queue);
&subs::land_queue_apply_progress($progress_snap);
my ($prog_live) = grep { $_->{'id'} eq '00000080' } @{ $progress_snap->{'live'} };
is($prog_live->{'tests_done'}, 23, 'the progress sidecar overlays the running ticket');
is($prog_live->{'tests'}, 42, 'and keeps its suite total');
my $frame = &subs::land_queue_progress_frame($progress_snap);
ok($frame && ref $frame->{'land_queue_progress'} eq 'ARRAY', 'the progress frame is small and keyed for the row');
is($frame->{'land_queue_progress'}[0]{'id'}, '00000080', 'naming the running ticket');
is($frame->{'land_queue_progress'}[0]{'tests_done'}, 23, 'with its finished count');
my $prog_summary = &subs::land_queue_summary({ %$progress_snap, source => 'local' });
my ($sum_live) = grep { $_->{'id'} eq '00000080' } @{ $prog_summary->{'live'} };
is($sum_live->{'tests_done'}, 23, 'and a summary carries the live progress');
my $sig_before = &subs::land_queue_signature($progress_snap);
open(my $pfh2, '>:raw', $progress_path) or die "write $progress_path: $!";
print $pfh2 encode_json({ pid => $$, done => 24, total => 42, tickets => [ '00000080' ] });
close $pfh2;
my $progress_after = &subs::land_queue_build($queue);
&subs::land_queue_apply_progress($progress_after);
isnt($sig_before, &subs::land_queue_signature($progress_after), 'a moved test counter changes the signature');
is(&subs::land_queue_structure_signature($progress_snap), &subs::land_queue_structure_signature($progress_after),
	'while the structure signature stays put');
unlink $progress_path;

# The summary re-checks liveness at serve time (a snapshot cached by dir
# mtime cannot notice a coordinator dying mid-suite), unless the snapshot's
# authority is explicitly remote - then the pid belongs to that machine.
my $manual = { ok => 1, counts => {}, recent => [],
	live => [ { id => 'x', state => 'running', pid => $$, pid_alive => 0, phase => 'suite' } ] };
is(&subs::land_queue_summary($manual)->{'live'}[0]{'pid_alive'}, 1,
	'a summary re-checks the pid instead of serving the build-time answer');
$manual->{'authority'} = { local => 0 };
is(&subs::land_queue_summary($manual)->{'live'}[0]{'pid_alive'}, 0,
	'a remote authority snapshot keeps its own machine\'s answer');

my $js = read_file("$FindBin::Bin/../public/js/manager/ide_land.js");
like($js, qr/Stale running/, 'the card words a dead-pid running ticket as stale');
like($js, qr/landQueueElapsed/, 'the card shows how long a running ticket has been going');
like($js, qr/coordinator pid/, 'and names the coordinator pid that is gone');
like($js, qr/landQueuePhaseNote/, 'and the wave phase a running ticket is in');
like($js, qr/function landQueueLoadingShow\b/, 'the Land pane paints the loading pane while its first summary is read');
like($js, qr/ide_land_loading/, 'the Land loading pane is marked apart from the mode-switch overlay');
like($js, qr/data-landed/, 'once a summary lands the pane stops showing the loading overlay');
like($js, qr/function landQueueProgress\b/, 'the card applies a websocket test-progress frame in place');
like($js, qr/closest\('\.claim_panel'\)\.hasClass\('is_active'\)/, 'the Land poll runs only while its Claims subpill is active');
like($js, qr/landQueueT\('Tests'\)/, 'a running suite names its finished/total test counter');
like($js, qr/addClass\('time'\)/, 'the updated age is a live house-clock time span');
like($js, qr/landing_queue_version/, 'a landed row marks its version span');
like($js, qr/'v' \+ ticket\.version/, 'and renders the bumped version with a v prefix after the ticket id');
my $ws_handler = read_file("$FindBin::Bin/../public/js/manager/websocket/01_message_handler.js");
like($ws_handler, qr/landQueueProgress\(data\['land_queue_progress'\]\)/, 'the websocket handler applies the progress frame');

done_testing();
