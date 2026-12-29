#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Land.pm scripts/land_lib.pl
# covers:    the quick watcher keeps a quiet queue on the stamp
#            fast-path, and a changed local queue builds only the summary
#            rows (counts/live/recent), never decoding the full history cache.
#            Summary and full snapshots agree on counts, live/recent and the
#            signature; a history route still rebuilds the full history when
#            the cache was written summary-only. The remote path compares the
#            small stamp instead of decoding its full cache every tick.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use Mojo::JSON qw(encode_json decode_json);

our ($HOME_BASE, $AUTHORITY, $QUEUE_DIR, @NUDGES);

BEGIN {
	no warnings 'redefine';
	*subs::rightNow = sub { time * 1000 };
	*subs::home = sub {
		my $path = shift;
		my $base = $HOME_BASE // '';
		$path =~ s{^~}{$base};
		return $path;
	};
}

require JawnOS::Domain::Land;

$HOME_BASE = tempdir(CLEANUP => 1);
my $queue  = tempdir(CLEANUP => 1);
$QUEUE_DIR = $queue;
$AUTHORITY = { ok => 1, local => 1 };

no warnings 'redefine';
*subs::device_setter = sub { 'computer' };
*subs::qa_device_kind_eligible = sub { 1 };
*subs::land_queue_authority = sub { $AUTHORITY };
*subs::land_queue_dir = sub { $QUEUE_DIR };
*Websocket::send = sub { push @NUDGES, $_[1]; return 1 };

my $real_build      = \&subs::land_queue_build;
my $real_cache_read = \&subs::land_queue_cache_read;

my $cache_read_calls = 0;
my @build_opts;
*subs::land_queue_build = sub {
	my ($dir, %opts) = @_;
	push @build_opts, \%opts;
	return $real_build->(@_);
};
*subs::land_queue_cache_read = sub {
	$cache_read_calls++;
	return $real_cache_read->(@_);
};

my $fetch_response;
my $fetch_opts;
*subs::land_queue_fetch = sub {
	my %opts = ref $_[0] eq 'HASH' ? %{ $_[0] } : @_;
	$fetch_opts = \%opts;
	return $fetch_response;
};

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
	open(my $fh, '>:raw', "$queue/$id.json") or die "write $queue/$id.json: $!";
	print $fh encode_json(\%ticket);
	close $fh;
	return 1;
}

sub bump_mtime {
	my $at = shift;
	utime($at, $at, $queue) or die "utime $queue: $!";
	return 1;
}

write_ticket('00000001', state => 'queued',  submitted_at => 1000, reason => 'first');
write_ticket('00000002', state => 'running', submitted_at => 1100, started_at => 1200, pid => $$);
write_ticket('00000003', state => 'landed',  submitted_at => 900,  started_at => 950, finished_at => 1050);
write_ticket('00000004', state => 'refused', submitted_at => 800,  started_at => 850, finished_at => 950);

# The summary-only build keeps the same counts, live rows, recent rows and
# signature as a full build, but carries no history rows.
my $full = $real_build->($queue);
my $summary = $real_build->($queue, summary => 1);
ok($summary->{'ok'}, 'the summary build succeeds');
ok(!exists $summary->{'history'}, 'the summary build omits the history array');
is($summary->{'summary_only'}, 1, 'and marks itself summary-only');
is_deeply($summary->{'counts'}, $full->{'counts'}, 'the summary has the same counts');
is_deeply($summary->{'live'}, $full->{'live'}, 'the summary has the same live rows');
is_deeply($summary->{'recent'}, $full->{'recent'}, 'the summary has the same recent rows');
is($summary->{'history_total'}, $full->{'history_total'}, 'and the same history total');
is(subs::land_queue_signature($summary), subs::land_queue_signature($full),
	'the summary signature matches the full one');

my $default_cache = "$HOME_BASE/.president/land_queue.json";

# First local tick: no stamp yet, so it builds summary rows, writes the cache,
# stamp and summary sidecar, and nudges. It must not decode a full cache.
$cache_read_calls = 0;
@build_opts = ();
@NUDGES = ();
my $out = subs::land_queue_watch_tick(local_view => 1);
like($out, qr/2 live, changed/, 'the first tick reports the live count and a change');
is($cache_read_calls, 0, 'the local watcher does not decode the full cache');
ok(@build_opts && $build_opts[-1]{summary}, 'the watcher builds a summary-only snapshot');
is(scalar @NUDGES, 1, 'a change nudges every tab once');
ok(-e $default_cache, 'the cache is written');
ok(-e "$default_cache.stamp", 'and the stamp');
ok(-e "$default_cache.summary", 'and the summary sidecar');
my $cache_doc = decode_json(do {
	open(my $fh, '<:raw', $default_cache) or die "read $default_cache: $!";
	local $/;
	<$fh>;
});
ok($cache_doc->{'snapshot'}{'summary_only'}, 'the cached snapshot is summary-only');
ok(!exists $cache_doc->{'snapshot'}{'history'}, 'and carries no history rows');

# Second local tick on the same directory mtime: the stamp answers it without
# building or decoding anything, and without a second nudge.
my $builds_before = scalar @build_opts;
$cache_read_calls = 0;
$out = subs::land_queue_watch_tick(local_view => 1);
is($out, 'land queue: 2 live, unchanged', 'a quiet queue answers from the stamp');
is($cache_read_calls, 0, 'the stamp fast-path decodes no cache');
is(scalar @build_opts, $builds_before, 'and builds no snapshot');
is(scalar @NUDGES, 1, 'and sends no extra nudge');

# A real queue change: the watcher builds summary rows again, still without
# reading the full cache, nudges, and moves the stamp signature.
write_ticket('00000005', state => 'landed', submitted_at => 1300, finished_at => 1400);
bump_mtime(time + 5);
$cache_read_calls = 0;
$out = subs::land_queue_watch_tick(local_view => 1);
like($out, qr/2 live, changed/, 'a new ticket reports changed');
is($cache_read_calls, 0, 'the changed local watcher decodes no full cache');
ok($build_opts[-1]{summary}, 'and still builds summary rows only');
is(scalar @NUDGES, 2, 'the real change nudges the tabs');
my $stamp = subs::land_queue_stamp_read();
is($stamp->{'signature'}, subs::land_queue_signature($real_build->($queue)),
	'the stamp signature follows the new queue');
is($stamp->{'counts'}{'landed'}, 2, 'and the stamp counts are current');

# A history route asking for the snapshot gets the full history: when the
# cache is summary-only it rebuilds rather than serving an empty drawer.
$cache_read_calls = 0;
my $history_snap = subs::land_queue_snapshot({ cache => 1 });
is(scalar @{ $history_snap->{'history'} || [] }, 5, 'the history route rebuilds the full history');
is($history_snap->{'history_total'}, 5, 'with every ticket');
ok(!$history_snap->{'summary_only'}, 'without the summary-only marker');
$cache_read_calls = 0;
my $cached_full = subs::land_queue_snapshot({ cache => 1 });
is(scalar @{ $cached_full->{'history'} || [] }, 5, 'a full cache answers history on the next read');

# Even with a full cache now on disk, the next changed tick avoids decoding it.
write_ticket('00000006', state => 'queued', submitted_at => 1500);
bump_mtime(time + 10);
$cache_read_calls = 0;
my $build_count = scalar @build_opts;
$out = subs::land_queue_watch_tick(local_view => 1);
like($out, qr/3 live, changed/, 'another new ticket reports changed');
is($cache_read_calls, 0, 'the watcher leaves the full cache undecoded');
ok(@build_opts > $build_count && $build_opts[-1]{summary}, 'and uses summary rows');
is(scalar @NUDGES, 3, 'and nudges again');

# A fresh summary index answers the summary build without decoding every
# ticket: counts (and the total) come from the index, the live and recent rows
# from the few full tickets they name, and the result matches the full build.
{
	require "$FindBin::Bin/../scripts/land_lib.pl";
	my $iq = tempdir(CLEANUP => 1);
	my $at = 1_700_000_000;
	for my $n (1 .. 12) {
		my $state = $n == 1 ? 'queued' : $n == 2 ? 'running'
			: ($n % 2 ? 'landed' : 'refused');
		my %t = (
			id => sprintf('0000%04d', 2000 + $n), branch => "agent/i$n",
			state => $state, submitted_at => $at + $n,
			$state eq 'running' ? (pid => $$, started_at => $at + 100 + $n) : (),
			($state eq 'queued' || $state eq 'running') ? ()
				: (started_at => $at + 200 + $n, finished_at => $at + 300 + $n),
		);
		LandQueue::write_ticket($iq, \%t);
	}
	my $full = $real_build->($iq);
	LandQueue::ticket_index_rows($iq);
	my $rows = subs::land_queue_index_rows($iq);
	ok(ref $rows eq 'ARRAY' && @$rows == 12,
		'the queue index is read while its directory mtime matches');
	my $indexed = $real_build->($iq, summary => 1);
	is_deeply($indexed->{'counts'}, $full->{'counts'},
		'the indexed summary counts match the full build');
	is_deeply($indexed->{'live'}, $full->{'live'}, 'the indexed live rows match');
	is_deeply($indexed->{'recent'}, $full->{'recent'}, 'the indexed recent rows match');
	is($indexed->{'history_total'}, $full->{'history_total'}, 'and the total');
	is(subs::land_queue_signature($indexed), subs::land_queue_signature($full),
		'and the signature');
	# Only the live and recent tickets are opened: corrupting the oldest finished
	# ticket file leaves the summary counts and total from the index intact,
	# where the full read would lose that ticket.
	my $old = sprintf('0000%04d', 2003);
	open(my $bad, '>', "$iq/$old.json") or die "write $iq/$old.json: $!";
	print $bad '{not json';
	close $bad;
	my $after = $real_build->($iq, summary => 1);
	is($after->{'counts'}{'landed'}, $indexed->{'counts'}{'landed'},
		'the indexed summary counts the ticket the full read would lose');
	is($after->{'total'}, 12, 'and keeps the total');
}

# The remote path also compares against the small stamp, not its full cache.
$AUTHORITY = { ok => 1, local => 0, target => { signatorial => 'a' x 16 } };
$fetch_response = {
	ok => 1,
	counts => { queued => 1, running => 0, landed => 4, other => 0 },
	live => [ { id => '00000006', state => 'queued' } ],
	recent => [ { id => '00000005', state => 'landed' } ],
	total => 5,
	history_total => 5,
	source => 'remote',
};
$cache_read_calls = 0;
@NUDGES = ();
$out = subs::land_queue_watch_tick(local_view => 1);
is($out, 'land queue: not the coding box', 'a non-coding box skips the landing watcher');
is($cache_read_calls, 0, 'a skipped tick reads no cache');
ok(!$fetch_opts, 'and never fetches the authority summary');
is(scalar @NUDGES, 0, 'and sends no nudge');

$AUTHORITY = { ok => 1, local => 1 };
$cache_read_calls = 0;
@NUDGES = ();
my $builds_closed = scalar @build_opts;
$out = subs::land_queue_watch_tick(targets => [], local_view => 0);
is($out, 'land queue: not in view', 'no Land pane in view skips the queue read');
is($cache_read_calls, 0, 'without reading the cache');
is(scalar @build_opts, $builds_closed, 'or building a snapshot');
is(scalar @NUDGES, 0, 'and without a nudge');

# The next authority tick rebuilds and relays once the stamp is cleared.
unlink "$default_cache.stamp";

# On the QA authority a changed summary is relayed to the screens whose IDE
# Land pane is open; a screen that opens Land later gets the quiet summary.
$AUTHORITY = { ok => 1, local => 1 };
$QUEUE_DIR = $queue;
my @relay;
my $relay_send = sub { my ($target, $params) = @_; push @relay, [ $target, $params ]; return 1; };
$out = subs::land_queue_watch_tick(targets => [ 'sig-laptop' ], self => 'sig-dev', send => $relay_send);
like($out, qr/3 live, changed, sent to 1/, 'a changed authority summary is relayed to an open IDE Land screen');
is(scalar @relay, 1, 'one signed relay is sent');
like($relay[0][1]{snapshot}, qr/"counts"/, 'with the shaped summary snapshot');
like($relay[0][1]{signature}, qr/\|/, 'and its signature');
@relay = ();
$out = subs::land_queue_watch_tick(targets => [ 'sig-laptop' ], self => 'sig-dev', send => $relay_send);
is($out, 'land queue: 3 live, unchanged', 'a quiet authority queue is not relayed again');
is(scalar @relay, 0, 'no duplicate relay is sent');
$out = subs::land_queue_watch_tick(targets => [ 'sig-laptop', 'sig-phone' ], self => 'sig-dev', send => $relay_send);
like($out, qr/3 live, unchanged, sent to 1/, 'a screen that opens IDE Land later gets the current summary');
is(scalar @relay, 1, 'only the new target is sent to');
is($relay[0][0], 'sig-phone', 'and it is the new screen');

# A suite's progress sidecar is read on the stamp fast path: only the counter
# moves, so the watcher sends a progress-only frame (no summary fetch, no nudge).
$AUTHORITY = { ok => 1, local => 1 };
$QUEUE_DIR = $queue;
write_ticket('00000007', state => 'running', submitted_at => 1600, started_at => 1650,
	pid => $$, result => { phase => 'suite', scope => 'paths', tests => 10 });
bump_mtime(time + 20);
@NUDGES = ();
my $builds = scalar @build_opts;
$out = subs::land_queue_watch_tick(local_view => 1);
like($out, qr/4 live, changed/, 'a new running suite ticket is picked up');
ok(@build_opts > $builds && $build_opts[-1]{summary}, 'as a summary-only snapshot');
is(scalar @NUDGES, 1, 'with one frame');
my $progress_file = "$queue.progress";
open(my $pfh, '>:raw', $progress_file) or die "write $progress_file: $!";
print $pfh encode_json({ pid => $$, done => 4, total => 10, tickets => [ '00000007' ] });
close $pfh;
@NUDGES = ();
$builds = scalar @build_opts;
$out = subs::land_queue_watch_tick(local_view => 1);
like($out, qr/4 live, changed/, 'the suite progress reports changed');
is(scalar @build_opts, $builds, 'without rebuilding the queue snapshot');
is(scalar @NUDGES, 1, 'with one frame');
ok(!exists $NUDGES[0]{'land_queue'}, 'the progress frame carries no changed nudge');
is($NUDGES[0]{'land_queue_progress'}[0]{'id'}, '00000007', 'and names the running ticket');
is($NUDGES[0]{'land_queue_progress'}[0]{'tests_done'}, 4, 'with its finished count');
is($NUDGES[0]{'land_queue_progress'}[0]{'tests'}, 10, 'and its total');
@NUDGES = ();
$out = subs::land_queue_watch_tick(local_view => 1);
is($out, 'land queue: 4 live, unchanged', 'an unchanged counter answers from the stamp');
is(scalar @NUDGES, 0, 'with no second frame');
unlink $progress_file;

done_testing();
