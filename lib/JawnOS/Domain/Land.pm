#!/usr/bin/perl
package subs;

# Land: the landing queue's read-only view for Configure -> Plat -> QA.
#
# The queue is not a database table. It is one JSON ticket per landing in
# `<git-common-dir>/land-queue`, written by scripts/land_lib.pl. The view reads
# that directory on the machine chosen for the nightly QA run (the same machine
# that owns the primary checkout), keeps a small snapshot in
# `~/.president/land_queue.json`, and tells the screens when it changes.
#
# Two rules shape this module:
#
#   - Do not hand the raw queue to the browser. A ticket's `result.excerpt` is
#     suite output and can contain arbitrary bytes; this keeps only the fields
#     the card shows and sanitizes every string. It also never returns the full
#     history in a thirty-second refresh.
#   - Do not read the whole history on every tick. The directory's mtime is the
#     cheap change signal: an unchanged directory reuses the cached snapshot,
#     and a changed one is read once by the watcher, not by the request. A
#     summary request reads a small sidecar written beside the cache, so the
#     card's thirty-second refresh never decodes the history either.
#
# The history is spliced: a single response is capped at 1,000 tickets and the
# card pages 50 at a time, so a queue that grows for years stays bounded.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use Encode ();
use File::Path qw(make_path);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Mojo::JSON qw(encode_json decode_json);
use Symbol qw(gensym);
use Time::HiRes ();

my $HISTORY_PAGE   = 50;
my $HISTORY_SPLICE = 1000;
my $RECENT_LIMIT   = 8;
my $CACHE_MAX_AGE  = 120;

my @STATES = qw(queued running landed refused blocked superseded unknown);

my $land_dir_memo;

sub land_queue_cache_path {
	my ($path) = @_;
	return $path if defined $path && length $path;
	return &subs::home('~/.president/land_queue.json');
}

sub land_queue_page_size { return $HISTORY_PAGE }
sub land_queue_splice_size { return $HISTORY_SPLICE }

# A string safe to keep and encode: valid characters, no controls, one line,
# bounded. A ticket's reason can arrive as a byte string from a suite excerpt.
sub land_queue_text {
	my ($value) = @_;
	return '' unless defined $value;
	$value = "$value";
	my $bytes = eval { Encode::encode('UTF-8', $value, Encode::FB_DEFAULT()) };
	$bytes = $value unless defined $bytes;
	my $text = eval { Encode::decode('UTF-8', $bytes, Encode::FB_DEFAULT()) };
	$text = $value unless defined $text;
	$text =~ s/[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]//g;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	$text = substr($text, 0, 500) . '...' if length($text) > 500;
	return $text;
}

sub land_queue_number {
	my ($value) = @_;
	return 0 unless defined $value && $value =~ /^\d+(?:\.\d+)?$/;
	return 0 + $value;
}

# Git without a shell, and without the environment variables a hook exports
# into its children. A failure is (127, '') so a machine without git or a
# checkout simply has no queue to show.
sub land_queue_git {
	my (@args) = @_;
	local %ENV = %ENV;
	delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, 'git', @args) };
	return (127, '') unless $pid;
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return ($? >> 8, $stdout);
}

# One ticket per JSON file. Mojo::JSON decodes the common valid-UTF-8 ticket
# about four times faster than JSON::PP; a refusal can keep raw suite bytes in
# result.excerpt, which Mojo::JSON rejects, so those files fall back to
# JSON::PP. This view drops excerpt but the file itself must still decode.
sub land_queue_tickets {
	my ($dir) = @_;
	opendir(my $dh, $dir) or return [];
	my @paths = map { "$dir/$_" } grep { /^\d+\.json$/ } readdir $dh;
	closedir $dh;
	my @tickets;
	for my $path (@paths) {
		open(my $fh, '<:raw', $path) or next;
		local $/;
		my $raw = <$fh>;
		close $fh;
		my $ticket = eval { decode_json($raw) };
		$ticket = eval { JSON::PP->new->decode($raw) }
			unless ref $ticket eq 'HASH';
		push @tickets, $ticket if ref $ticket eq 'HASH';
	}
	return [ sort {
		($a->{'submitted_at'} // 0) <=> ($b->{'submitted_at'} // 0)
			|| ($a->{'id'} // '') cmp ($b->{'id'} // '')
	} @tickets ];
}

# The queue's summary index (scripts/land_lib.pl writes it beside the queue
# directory): one line per ticket with the scalar fields a summary needs, so a
# changed queue builds its counts/live/recent rows without decoding every
# ticket. Trusted only while the header's directory mtime matches the directory
# now; a missing or stale index falls back to the full read.
sub land_queue_index_rows {
	my ($dir) = @_;
	return undef unless defined $dir && length $dir;
	open(my $fh, '<:raw', "$dir.index") or return undef;
	local $/;
	my $text = <$fh>;
	close $fh;
	return undef unless defined $text && length $text;
	my @lines = split /\n/, $text;
	my $head = shift @lines;
	my ($tag, $ver, $mtime, $count) = split /\t/, ($head // '');
	return undef unless ($tag // '') eq 'landq' && ($ver // '') eq '2';
	my @st = Time::HiRes::stat($dir);
	my $now = @st ? sprintf('%.6f', $st[9]) : '0';
	return undef unless ($mtime // '') eq $now;
	my @rows;
	for my $line (@lines) {
		next unless length $line;
		my @f = split /\t/, $line, -1;
		next unless @f >= 6;
		my $id = $f[0];
		next unless length $id && $id =~ /^\d+$/;
		my $branch = $f[3] // '';
		$branch =~ s/\\([\\tnr])/$1 eq 't' ? "\t" : $1 eq 'n' ? "\n" : $1 eq 'r' ? "\r" : '\\'/ge;
		push @rows, {
			id           => $id,
			state        => $f[1] // 'queued',
			submitted_at => &land_queue_number($f[2]),
			branch       => $branch,
			mtime        => &land_queue_number($f[4]),
			started_at   => &land_queue_number($f[6]),
			finished_at  => &land_queue_number($f[7]),
		};
	}
	return undef if defined $count && $count =~ /^\d+$/ && $count != @rows;
	return \@rows;
}

sub land_queue_ticket_file {
	my ($dir, $id) = @_;
	return undef unless defined $dir && length $dir
		&& defined $id && $id =~ /^\d+$/;
	open(my $fh, '<:raw', "$dir/$id.json") or return undef;
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $ticket = eval { decode_json($raw) };
	$ticket = eval { JSON::PP->new->decode($raw) }
		unless ref $ticket eq 'HASH';
	return ref $ticket eq 'HASH' ? $ticket : undef;
}

# The summary rows from the index: counts and totals from every row, full live
# tickets (there are only a few), and the recent finished rows from a window
# ranked by the index timestamp and re-sorted by the full ticket's own times.
sub land_queue_build_from_index {
	my ($dir, $rows) = @_;
	return undef unless ref $rows eq 'ARRAY';
	my %counts = map { $_ => 0 } @STATES;
	my $total = 0;
	my (@live_rows, @terminal);
	for my $row (@$rows) {
		my $state = lc($row->{'state'} // 'queued');
		$state = 'unknown' unless grep { $_ eq $state } @STATES;
		$counts{$state}++;
		$total++;
		if ($state eq 'queued' || $state eq 'running') {
			push @live_rows, $row;
			next;
		}
		my $finished  = &land_queue_number($row->{'finished_at'});
		my $started   = &land_queue_number($row->{'started_at'});
		my $submitted = &land_queue_number($row->{'submitted_at'});
		my $time = $finished || $started || $submitted
			|| &land_queue_number($row->{'mtime'});
		push @terminal, [ $time, $row->{'id'} // '', $row ];
	}
	my @live;
	for my $row (sort {
		($a->{'submitted_at'} <=> $b->{'submitted_at'})
			|| (($a->{'id'} // '') cmp ($b->{'id'} // ''))
	} @live_rows) {
		my $ticket = &land_queue_ticket_file($dir, $row->{'id'}) or next;
		my $lrow = &land_queue_ticket($ticket) or next;
		push @live, $lrow;
	}
	my $position = 0;
	$_->{'position'} = ++$position for @live;
	my $window = $RECENT_LIMIT * 4;
	@terminal = sort {
		($b->[0] <=> $a->[0]) || ($b->[1] cmp $a->[1])
	} @terminal;
	@terminal = @terminal[0 .. $window - 1] if @terminal > $window;
	my @recent_candidates;
	for my $cand (@terminal) {
		my $ticket = &land_queue_ticket_file($dir, $cand->[2]{'id'}) or next;
		my $finished  = &land_queue_number($ticket->{'finished_at'});
		my $started   = &land_queue_number($ticket->{'started_at'});
		my $submitted = &land_queue_number($ticket->{'submitted_at'});
		my $start = $started || $submitted;
		my $time  = $finished || $start || 0;
		push @recent_candidates,
			[ $time, &land_queue_text($ticket->{'id'}), $ticket ];
	}
	@recent_candidates = sort {
		($b->[0] <=> $a->[0]) || ($b->[1] cmp $a->[1])
	} @recent_candidates;
	splice @recent_candidates, $RECENT_LIMIT if @recent_candidates > $RECENT_LIMIT;
	my @recent = map { &land_queue_ticket($_->[2]) } @recent_candidates;
	return {
		ok            => 1,
		counts        => \%counts,
		live          => \@live,
		recent        => \@recent,
		total         => $total,
		history_total => $total,
		generated_at  => time,
		source        => 'local',
		dir           => $dir,
		summary_only  => 1,
	};
}

# The queue directory on this checkout, or undef when this machine has none.
# Deliberately read-only: scripts/land_lib.pl's queue_dir() creates the folder,
# and a view must not invent a landing queue on a machine that has none.
sub land_queue_dir {
	my ($dir) = @_;
	return $dir if defined $dir && length $dir;
	return $land_dir_memo if defined $land_dir_memo;
	my ($rc, $root) = &land_queue_git('rev-parse', '--show-toplevel');
	$root =~ s/\s+$// if defined $root;
	return $land_dir_memo = '' unless $rc == 0 && defined $root && length $root;
	my ($crc, $common) = &land_queue_git('rev-parse', '--path-format=absolute', '--git-common-dir');
	$common =~ s/\s+$// if defined $common;
	if ($crc != 0 || !defined $common || $common !~ m{^/}) {
		($crc, $common) = &land_queue_git('rev-parse', '--git-common-dir');
		$common =~ s/\s+$// if defined $common;
		$common = abs_path($common) if $crc == 0 && defined $common && length $common && $common !~ m{^/};
	}
	return $land_dir_memo = '' if $crc != 0 || !defined $common || !length $common;
	my $queue = "$common/land-queue";
	$land_dir_memo = -d $queue ? $queue : '';
	return length $land_dir_memo ? $land_dir_memo : undef;
}

# Is the coordinator pid a ticket names still alive on the machine that
# reads the queue? It is built and served on that machine (the authority), so
# the check is local. Undef means "cannot know": no pid, or a pid that is not
# a number. A zombie is dead for this purpose - its parent has not reaped it
# only because the parent is gone too.
sub land_queue_pid_alive {
	my ($pid) = @_;
	return undef unless defined $pid && $pid =~ /^\d+$/ && $pid > 0;
	return 0 unless kill(0, $pid);
	if (open(my $fh, '<', "/proc/$pid/status")) {
		while (my $line = <$fh>) {
			if ($line =~ /^State:\s*(\S)/) {
				close $fh;
				return $1 eq 'Z' ? 0 : 1;
			}
		}
		close $fh;
	}
	return 1;
}

my %LAND_PHASES = map { $_ => 1 } qw(integrating suite pushing);
my %LAND_SCOPES = map { $_ => 1 } qw(full paths none);

# One ticket as the card holds it. No result excerpt, no worktree. A running
# ticket also carries the coordinator's live progress (its wave phase from
# LandQueue::stamp_phase, its attempt count) and whether the pid it names is
# alive here, so a ticket left "running" by a dead coordinator reads as stale
# instead of indistinguishable from work in flight.
sub land_queue_ticket {
	my ($ticket) = @_;
	return undef unless ref $ticket eq 'HASH';
	my $state = lc($ticket->{'state'} // 'queued');
	$state = 'unknown' unless grep { $_ eq $state } @STATES;
	my $submitted = &land_queue_number($ticket->{'submitted_at'});
	my $started   = &land_queue_number($ticket->{'started_at'});
	my $finished  = &land_queue_number($ticket->{'finished_at'});
	my $start     = $started || $submitted;
	my $pid       = int($ticket->{'pid'} // 0);
	my %row = (
		id           => &land_queue_text($ticket->{'id'}),
		state        => $state,
		branch       => &land_queue_text($ticket->{'branch'}),
		agent        => &land_queue_text($ticket->{'agent'}),
		box          => &land_queue_text($ticket->{'box'}),
		reason       => &land_queue_text($ticket->{'reason'}),
		submitted_at => int($submitted),
		started_at   => int($started),
		finished_at  => int($finished),
		start_time   => $start ? int($start) : 0,
		end_time     => $finished ? int($finished) : 0,
		position     => 0,
		pid          => $pid,
		attempts     => int($ticket->{'attempts'} // 0),
		pid_alive    => ($state eq 'running' && $pid > 0)
			? &land_queue_pid_alive($pid) : undef,
	);
	if ($state eq 'running' && ref $ticket->{'result'} eq 'HASH') {
		my $phase = $ticket->{'result'}{'phase'} // '';
		$row{'phase'} = $phase if $LAND_PHASES{$phase};
		my $scope = $ticket->{'result'}{'scope'} // '';
		$row{'scope'} = $scope if $LAND_SCOPES{$scope};
		my $tests = $ticket->{'result'}{'tests'};
		$row{'tests'} = int($tests)
			if defined $tests && $tests =~ /^\d+$/;
		my $done = $ticket->{'result'}{'done'};
		$row{'tests_done'} = int($done)
			if defined $done && $done =~ /^\d+$/;
	}
	# A landed wave records the version its bump produced (result.version,
	# e.g. 0.1.7491); forward only that scalar, never the whole result/excerpt.
	if ($state eq 'landed' && ref $ticket->{'result'} eq 'HASH') {
		my $version = $ticket->{'result'}{'version'};
		$row{'version'} = $version
			if defined $version && $version =~ /^\d+\.\d+\.\d+$/;
	}
	return \%row;
}

# Live progress for a running wave's suite: the coordinator writes a tiny sidecar
# beside the queue directory (not inside it, so test completions never move the
# directory mtime) naming the wave's ticket ids and how many tests have finished.
# The watcher reads it on the stamp fast path and overlays tests_done on the live
# rows; a dead coordinator's record is ignored by its pid.
sub land_queue_progress_path {
	my ($dir) = @_;
	return undef unless defined $dir && length $dir;
	return "$dir.progress";
}

sub land_queue_progress_read {
	my ($dir) = @_;
	my $path = &land_queue_progress_path($dir);
	return undef unless defined $path;
	open(my $fh, '<:raw', $path) or return undef;
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $rec = eval { decode_json($raw) };
	return undef unless ref $rec eq 'HASH';
	my $pid = int($rec->{'pid'} // 0);
	return undef if $pid > 0 && !&land_queue_pid_alive($pid);
	return $rec;
}

sub land_queue_progress_signature {
	my ($dir) = @_;
	my $rec = &land_queue_progress_read($dir);
	return '' unless ref $rec eq 'HASH';
	my @ids = sort grep { defined && length } @{ (ref $rec->{'tickets'} eq 'ARRAY') ? $rec->{'tickets'} : [] };
	return join('/', int($rec->{'done'} // 0), int($rec->{'total'} // 0)) . ':' . join(',', @ids);
}

sub land_queue_apply_progress {
	my ($snap) = @_;
	return $snap unless ref $snap eq 'HASH' && ref $snap->{'live'} eq 'ARRAY';
	return $snap unless ($snap->{'source'} // '') eq 'local';
	my $rec = &land_queue_progress_read($snap->{'dir'});
	return $snap unless ref $rec eq 'HASH';
	my %tick = map { ($_ => 1) } grep { defined && length } @{ (ref $rec->{'tickets'} eq 'ARRAY') ? $rec->{'tickets'} : [] };
	my $done  = int($rec->{'done'} // 0);
	my $total = int($rec->{'total'} // 0);
	for my $row (@{ $snap->{'live'} }) {
		next unless ref $row eq 'HASH';
		next unless %tick && $tick{$row->{'id'} // ''};
		next unless ($row->{'state'} // '') eq 'running' && ($row->{'phase'} // '') eq 'suite';
		$row->{'tests_done'} = $done;
		$row->{'tests'} = $total if $total > 0;
	}
	return $snap;
}

# The small data a websocket frame carries while a suite runs: only the running
# tickets' test counters, so a watching screen updates in place instead of
# fetching the whole summary page.
sub land_queue_progress_frame {
	my ($snap) = @_;
	my @rows;
	if (ref $snap eq 'HASH' && ref $snap->{'live'} eq 'ARRAY') {
		for my $row (@{ $snap->{'live'} }) {
			next unless ref $row eq 'HASH';
			next unless ($row->{'state'} // '') eq 'running';
			next unless defined $row->{'tests_done'};
			push @rows, {
				id         => $row->{'id'} // '',
				tests_done => int($row->{'tests_done'} // 0),
				tests      => int($row->{'tests'} // 0),
				phase      => $row->{'phase'} // 'suite',
				($row->{'scope'} ? (scope => $row->{'scope'}) : ()),
			};
		}
	}
	return @rows ? { land_queue_progress => \@rows } : undef;
}

# Read the queue and shape it. This is the only full read; a route calls it
# once if no snapshot exists yet. With summary => 1 it keeps only what a
# thirty-second watcher or summary needs (counts, live, recent) and skips the
# history rows and their sort; the watcher calls it when the directory's mtime
# changed.
sub land_queue_build {
	my ($dir, %opts) = @_;
	my $summary_only = $opts{'summary'} ? 1 : 0;
	unless (defined $dir && -d $dir) {
		my $empty = {
			ok => 1, empty => 1, counts => { map { $_ => 0 } @STATES },
			live => [], recent => [], total => 0, history_total => 0,
			generated_at => time, source => 'local', dir => '',
		};
		if ($summary_only) { $empty->{'summary_only'} = 1 }
		else { $empty->{'history'} = [] }
		return $empty;
	}
	if ($summary_only) {
		my $index_rows = &land_queue_index_rows($dir);
		if (ref $index_rows eq 'ARRAY') {
			my $indexed = &land_queue_build_from_index($dir, $index_rows);
			return $indexed if ref $indexed eq 'HASH';
		}
	}
	my $tickets = &land_queue_tickets($dir);
	return { ok => 0, error => 'the landing queue could not be read' }
		unless ref $tickets eq 'ARRAY';

	my %counts = map { $_ => 0 } @STATES;
	my (@history, @live, @recent_candidates);
	my $total = 0;
	foreach my $ticket ( @{$tickets} ) {
		if ($summary_only) {
			my $state = lc($ticket->{'state'} // 'queued');
			$state = 'unknown' unless grep { $_ eq $state } @STATES;
			if ($state eq 'queued' || $state eq 'running') {
				my $row = &land_queue_ticket($ticket) or next;
				push @live, $row;
			}
			else {
				my $finished  = &land_queue_number($ticket->{'finished_at'});
				my $started   = &land_queue_number($ticket->{'started_at'});
				my $submitted = &land_queue_number($ticket->{'submitted_at'});
				my $start = $started || $submitted;
				my $time  = $finished || $start || 0;
				push @recent_candidates,
					[ $time, &land_queue_text($ticket->{'id'}), $ticket ];
			}
			$counts{ $state }++;
			$total++;
			next;
		}
		my $row = &land_queue_ticket($ticket) or next;
		$counts{ $row->{'state'} }++;
		$total++;
		push @history, $row;
		push @live, $row if $row->{'state'} eq 'queued' || $row->{'state'} eq 'running';
	}

	@live = sort {
		($a->{'submitted_at'} <=> $b->{'submitted_at'}) || ($a->{'id'} cmp $b->{'id'})
	} @live;
	my $position = 0;
	$_->{'position'} = ++$position for @live;

	my @recent;
	if ($summary_only) {
		@recent_candidates = sort {
			($b->[0] <=> $a->[0]) || ($b->[1] cmp $a->[1])
		} @recent_candidates;
		splice @recent_candidates, $RECENT_LIMIT if @recent_candidates > $RECENT_LIMIT;
		@recent = map { &land_queue_ticket($_->[2]) } @recent_candidates;
	}
	else {
		@history = sort {
			my $at = $a->{'finished_at'} || $a->{'start_time'} || 0;
			my $bt = $b->{'finished_at'} || $b->{'start_time'} || 0;
			($bt <=> $at) || ($b->{'id'} cmp $a->{'id'})
		} @history;
		@recent = grep { $_->{'state'} ne 'queued' && $_->{'state'} ne 'running' } @history;
		splice @recent, $RECENT_LIMIT if @recent > $RECENT_LIMIT;
	}

	my $snap = {
		ok            => 1,
		counts        => \%counts,
		live          => \@live,
		recent        => \@recent,
		total         => $total,
		history_total => $total,
		generated_at  => time,
		source        => 'local',
		dir           => $dir,
	};
	if ($summary_only) { $snap->{'summary_only'} = 1 }
	else { $snap->{'history'} = \@history }
	return $snap;
}

# The snapshot, reused from the cache while the directory has not moved. The
# cache's mtime check is what keeps a quiet queue free: an unchanged directory
# never pays for decoding 2,000 tickets. summary => 1 asks for a summary-only
# snapshot (no history rows); refresh => 1 skips the cache-hit read because the
# watcher already proved the mtime moved from its small stamp.
sub land_queue_snapshot {
	my %opts = ref $_[0] eq 'HASH' ? %{ $_[0] } : @_;
	my $dir = defined $opts{'dir'} && length $opts{'dir'}
		? $opts{'dir'} : &land_queue_dir();
	my $now = time;
	my $want_history = $opts{'summary'} ? 0 : 1;
	unless (defined $dir && length $dir) {
		return { ok => 1, empty => 1, counts => { map { $_ => 0 } @STATES },
			live => [], recent => [], total => 0, history_total => 0,
			($want_history ? (history => []) : (summary_only => 1)),
			generated_at => $now, source => 'local', dir => '' };
	}
	my $mtime = (stat($dir))[9] // 0;
	my $path  = $opts{'cache_path'};
	if ($opts{'cache'} && !$opts{'refresh'}) {
		if (!$want_history) {
			my $summary = &land_queue_summary_cached($path, $dir, $mtime);
			if (ref $summary eq 'HASH') {
				$summary->{'summary_only'} = 1;
				return $summary;
			}
		}
		else {
			my $cached = &land_queue_cache_read($path);
			if (ref $cached eq 'HASH' && ref $cached->{'snapshot'} eq 'HASH'
				&& (($cached->{'source'} // '') eq 'local')
				&& (($cached->{'dir'} // '') eq $dir)
				&& (($cached->{'dir_mtime'} // -1) == $mtime)) {
				my $snap = $cached->{'snapshot'};
				# A summary-only cache carries no history; a route asking for
				# history must rebuild it instead of serving an empty drawer.
				if (ref $snap->{'history'} eq 'ARRAY' && !$snap->{'summary_only'}) {
					# A cache written before the summary sidecar existed has none. Seed it
					# here, or a quiet queue would keep paying for the full decode because
					# no snapshot is being built to write a sidecar.
					&land_queue_summary_write($snap, $path)
						unless defined &land_queue_summary_cached($path, $dir, $mtime);
					return $snap;
				}
			}
		}
	}
	my $snap = &land_queue_build($dir, $want_history ? () : (summary => 1));
	return $snap unless $snap->{'ok'};
	$snap->{'dir'}       = $dir;
	$snap->{'dir_mtime'} = $mtime;
	$snap->{'generated_at'} = $now;
	$snap->{'source'}    = 'local';
	&land_queue_cache_write($snap, &land_queue_signature($snap), $path) if $opts{'cache'};
	return $snap;
}

# A page of history, newest first. A range narrows it to tickets whose start is
# inside it. limit is clamped to the splice size; the card pages 50 at a time.
sub land_queue_history {
	my ($snap, %opts) = @_;
	my @rows = ref $snap eq 'HASH' && ref $snap->{'history'} eq 'ARRAY'
		? @{ $snap->{'history'} } : ();
	my $start = $opts{'start'};
	$start = undef unless defined $start && $start =~ /^\d+$/ && $start > 0;
	my $end = $opts{'end'};
	$end = undef unless defined $end && $end =~ /^\d+$/ && $end > 0;
	@rows = grep { ($_->{'start_time'} || 0) >= $start } @rows if defined $start;
	@rows = grep { ($_->{'start_time'} || 0) <= $end } @rows if defined $end;

	my $total = scalar(@rows);
	my $limit = $opts{'limit'};
	$limit = $HISTORY_PAGE unless defined $limit && $limit =~ /^\d+$/ && $limit > 0;
	$limit = $HISTORY_SPLICE if $limit > $HISTORY_SPLICE;
	my $offset = $opts{'offset'};
	$offset = 0 unless defined $offset && $offset =~ /^\d+$/ && $offset > 0;
	$offset = $total if $offset > $total;

	my @page;
	if ($offset < $total) {
		my $last = $offset + $limit - 1;
		$last = $total - 1 if $last > $total - 1;
		@page = @rows[$offset .. $last];
	}
	return {
		ok            => 1,
		history       => \@page,
		history_total => $total,
		history_offset => $offset,
		history_limit  => $limit,
		history_splice => $HISTORY_SPLICE,
		history_next   => ($offset + $limit < $total ? $offset + $limit : undef),
		(defined $start ? (history_start => $start) : ()),
		(defined $end   ? (history_end   => $end)   : ()),
	};
}

# The live rows as a summary serves them, with each running ticket's pid
# re-checked now. A snapshot is cached by the queue directory's mtime, and a
# suite runs for minutes without writing a ticket, so a pid_alive frozen at
# build time would keep calling a dead coordinator alive for the whole wave.
# The re-check is only ours to make when this machine is the queue's machine:
# a snapshot whose authority is explicitly remote names a pid on that other
# machine, and its own summary already answered for it.
sub land_queue_live_rows {
	my ($snap) = @_;
	my $live = (ref $snap eq 'HASH' && ref $snap->{'live'} eq 'ARRAY')
		? $snap->{'live'} : [];
	return $live
		if ref $snap->{'authority'} eq 'HASH'
			&& exists $snap->{'authority'}{'local'}
			&& !$snap->{'authority'}{'local'};
	return [ map {
		(ref $_ eq 'HASH' && ($_->{'state'} // '') eq 'running' && ($_->{'pid'} // 0) > 0)
			? { %$_, pid_alive => &land_queue_pid_alive($_->{'pid'}) }
			: $_
	} @{$live} ];
}

# What a thirty-second refresh needs: counts, the live tickets, the last few
# finished ones, and the timestamps. History is a separate, on-demand request.
sub land_queue_summary {
	my ($snap) = @_;
	$snap = {} unless ref $snap eq 'HASH';
	my $live = &land_queue_live_rows($snap);
	&land_queue_apply_progress({ %$snap, live => $live });
	return {
		ok            => ($snap->{'ok'} // 1),
		empty         => ($snap->{'empty'} ? 1 : 0),
		counts        => $snap->{'counts'} || { map { $_ => 0 } @STATES },
		live          => $live,
		recent        => $snap->{'recent'} || [],
		total         => ($snap->{'total'} // 0),
		history_total => ($snap->{'history_total'} // 0),
		generated_at  => ($snap->{'generated_at'} || 0),
		source        => ($snap->{'source'} || ''),
		dir           => ($snap->{'dir'} || ''),
		dir_mtime     => ($snap->{'dir_mtime'} || 0),
		($snap->{'error'} ? (error => $snap->{'error'}) : ()),
	};
}

sub land_queue_structure_signature {
	my ($snap) = @_;
	$snap = {} unless ref $snap eq 'HASH';
	my $counts = $snap->{'counts'} || {};
	my $live = join(',', map {
		($_->{'id'} // '') . ':' . ($_->{'state'} // '')
			. ':' . ($_->{'phase'} // '') . ':' . ($_->{'scope'} // '')
			. ':' . ($_->{'tests'} // '') . ':' . ($_->{'attempts'} // 0)
			. ':' . (defined $_->{'pid_alive'} ? $_->{'pid_alive'} : '')
	} @{ $snap->{'live'} || [] });
	my $recent = join(',', map { ($_->{'id'} // '') . ':' . ($_->{'state'} // '') }
		@{ $snap->{'recent'} || [] });
	return join('|',
		map { "$_=" . ($counts->{$_} // 0) } @STATES,
		($snap->{'total'} // 0),
		($snap->{'history_total'} // 0),
		$live,
		$recent,
	);
}

# A cheap identity for "did the queue change". The card never needs the exact
# delta; a changed count, branch id or finished row is enough to tell the house.
# The test counter is part of the signature so a suite's progress moves it; the
# structure signature omits the counter so the watcher can send just that data.
sub land_queue_signature {
	my ($snap) = @_;
	$snap = {} unless ref $snap eq 'HASH';
	my $progress = join(',', map {
		($_->{'id'} // '') . ':' . (defined $_->{'tests_done'} ? $_->{'tests_done'} : '')
	} @{ $snap->{'live'} || [] });
	return &land_queue_structure_signature($snap) . '|done=' . $progress;
}

# The machine chosen for the nightly QA run owns the queue. An empty setting,
# the literal none and this machine's own signatorial all mean the local
# checkout; a remote signatorial must resolve through the same roster and the
# same computer/server rule the QA picker uses.
sub land_queue_authority {
	my $value = eval { &qa_nightly_device() };
	$value = '' unless defined $value;
	my $self = eval { &signatorial_designer() } // '';
	my $host = eval { &machine_hostname() } // '';
	if (!length $value || $value eq 'none' || (length $self && $value eq $self)) {
		return {
			ok => 1, local => 1,
			signatorial => $self,
			hostname => $host,
			label => ($host || 'this machine'),
			qa_nightly => $value,
			off => ($value eq 'none' ? 1 : 0),
		};
	}
	my $target = eval { &qa_target_lookup($value) };
	if (ref $target eq 'HASH' && !$target->{'local'}) {
		my $label = $target->{'hostname'} || $target->{'fqdn'} || $target->{'signatorial'} || $value;
		return {
			ok => 1, local => 0,
			target => $target,
			signatorial => $target->{'signatorial'},
			hostname => $label,
			label => $label,
			qa_nightly => $value,
		};
	}
	return {
		ok => 0,
		error => 'the QA nightly machine is not in the house roster',
		qa_nightly => $value,
	};
}

# Ask the authority over the signed peer rail. The authority's route verifies
# the pinned signature and answers from its own queue; this machine never needs
# a session cookie or an ssh login.
sub land_queue_fetch {
	my %opts = ref $_[0] eq 'HASH' ? %{ $_[0] } : @_;
	my $target = $opts{'target'};
	return { ok => 0, error => 'no landing authority was named' }
		unless ref $target eq 'HASH' && ($target->{'signatorial'} // '') =~ /^[0-9a-f]{16,64}$/i;
	my $hop_row = { %{$target} };
	delete $hop_row->{'cookie'};
	my $hop = eval { &remote_useragent_maker({ signatorial => $target->{'signatorial'}, rm => $hop_row }) };
	return { ok => 0, error => 'no route to the landing authority' }
		unless $hop && $hop->{'ua'} && $hop->{'manager'};
	my $sign = eval { &signatorial_designer() } // '';
	return { ok => 0, error => 'this machine has no signatorial' } unless length $sign;

	my @query = ( 'peer=1', 'signatorial=' . $sign );
	push @query, 'summary=1' if $opts{'summary'};
	if ($opts{'history'}) {
		my $limit = $opts{'limit'};
		$limit = $HISTORY_PAGE unless defined $limit && $limit =~ /^\d+$/ && $limit > 0;
		$limit = $HISTORY_SPLICE if $limit > $HISTORY_SPLICE;
		my $offset = $opts{'offset'};
		$offset = 0 unless defined $offset && $offset =~ /^\d+$/ && $offset > 0;
		push @query, 'history=1', 'offset=' . $offset, 'limit=' . $limit;
		push @query, 'start=' . int($opts{'start'})
			if defined $opts{'start'} && $opts{'start'} =~ /^\d+$/ && $opts{'start'} > 0;
		push @query, 'end=' . int($opts{'end'})
			if defined $opts{'end'} && $opts{'end'} =~ /^\d+$/ && $opts{'end'} > 0;
	}
	my $url = $hop->{'manager'} . '/manager/agent_tools/landing_queue?' . join('&', @query);
	my $res = eval { $hop->{'ua'}->inactivity_timeout(15)->get($url)->result };
	return { ok => 0, error => 'the landing authority did not answer' } unless $res;
	my $body = eval { decode_json($res->body) };
	return $body if ref $body eq 'HASH';
	return { ok => 0, error => 'the landing authority refused the request (is this machine paired with it?)' };
}

# Is the IDE Claims Land subpill actually in view? A window's roster entry says
# when it is hidden, and its data-workspace-section names the current pill.
my $_land_view_open = sub {
	my ($windows) = @_;
	return 0 unless ref $windows eq 'ARRAY';
	for my $w ( @{$windows} ) {
		next unless ref $w eq 'HASH';
		my $visible = lc($w->{'visible'} // '');
		next if $visible eq 'no' || $visible eq '0' || $visible eq 'false';
		next unless (($w->{'app'} // '') eq 'ide');
		return 1 if lc($w->{'section'} // '') eq 'land';
	}
	return 0;
};

# Which machines have the IDE Claims Land subpill open? Each machine's workspace
# roster carries the window's current sub-screen (the IDE stamps the Claims Land
# subpill as data-workspace-section); only those screens need the authority's push.
sub land_queue_watch_targets {
	my (%opts) = @_;
	my $house = ref $opts{'house'} eq 'HASH' ? $opts{'house'} : (eval { &subs::workspace_house_read() } || {});
	my $self = defined $opts{'self'} ? lc($opts{'self'}) : lc(eval { &subs::signatorial_designer() } || '');
	my $now = (defined $opts{'now'} && $opts{'now'} =~ /^\d+$/) ? int($opts{'now'}) : (eval { &subs::rightNow() } || time * 1000);
	my $stale_cut = $now - 15 * 60 * 1000;
	my $text = sub {
		my ($v) = @_;
		return '' unless defined $v && !ref $v;
		my $t = "$v";
		$t =~ s/^\s+|\s+$//g;
		return lc $t;
	};
	my %seen;
	for my $desk ( @{ (ref $house->{'workspaces'} eq 'ARRAY') ? $house->{'workspaces'} : [] } ) {
		next unless ref $desk eq 'HASH';
		my $rosters = ref $desk->{'rosters'} eq 'ARRAY' ? $desk->{'rosters'} : [];
		if (@{$rosters}) {
			for my $r ( @{$rosters} ) {
				next unless ref $r eq 'HASH';
				my $sig = $text->($r->{'signatorial'});
				next unless length $sig && $sig ne $self;
				my $updated = $r->{'updated'} // 0;
				next if $updated && $updated =~ /^\d+$/ && $updated < $stale_cut;
				$seen{$sig} = 1 if $_land_view_open->($r->{'windows'});
			}
		}
		else {
			my $host = $text->($desk->{'host'});
			next unless length $host && $host ne $self;
			$seen{$host} = 1 if $_land_view_open->($desk->{'windows'});
		}
	}
	return [ sort keys %seen ];
}

# Does this machine's own roster show the IDE Land pane? The watcher skips the
# queue read while nobody is looking at it.
my $_land_self_view = sub {
	my (%opts) = @_;
	my $house = ref $opts{'house'} eq 'HASH' ? $opts{'house'} : (eval { &subs::workspace_house_read() } || {});
	my $self = lc(defined $opts{'self'} ? $opts{'self'} : (eval { &subs::signatorial_designer() } || ''));
	return 0 unless length $self;
	for my $desk ( @{ (ref $house->{'workspaces'} eq 'ARRAY') ? $house->{'workspaces'} : [] } ) {
		next unless ref $desk eq 'HASH';
		my $rosters = ref $desk->{'rosters'} eq 'ARRAY' ? $desk->{'rosters'} : [];
		if (@{$rosters}) {
			for my $r ( @{$rosters} ) {
				next unless ref $r eq 'HASH';
				my $sig = lc(defined $r->{'signatorial'} ? "$r->{'signatorial'}" : '');
				$sig =~ s/^\s+|\s+$//g;
				return 1 if length $sig && $sig eq $self && $_land_view_open->($r->{'windows'});
			}
		}
		else {
			my $host = lc(defined $desk->{'host'} ? "$desk->{'host'}" : '');
			$host =~ s/^\s+|\s+$//g;
			return 1 if length $host && $host eq $self && $_land_view_open->($desk->{'windows'});
		}
	}
	return 0;
};

# Signed POST to one machine's landing_queue_peer route, the same signed rail
# the claim board relay and remote_relay use. The snapshot is the shaped
# summary (counts, live, recent), never the ticket history.
sub land_queue_relay_post {
	my ($sig, $params) = @_;
	return 0 unless defined $sig && length $sig;
	my $rows = eval { &subs::remote_machine_lister({ signatorial => $sig }) } || [];
	$rows = [ $rows ] if ref $rows eq 'HASH';
	my ($rm) = grep { ref $_ eq 'HASH' && (($_->{'signatorial'} // '') eq $sig) } @{$rows};
	return 0 unless $rm;
	my $peer = eval { &subs::remote_useragent_maker({ rm => $rm, signatorial => $sig }) };
	return 0 unless ref $peer eq 'HASH' && $peer->{'ua'} && $peer->{'manager'};
	my $res = eval {
		$peer->{'ua'}->inactivity_timeout(5)->post(
			$peer->{'manager'} . '/manager/agent_tools/landing_queue_peer' => form => $params
		)->result
	};
	my $answer = ($res && eval { $res->is_success }) ? eval { decode_json($res->body || '') } : undef;
	return 1 if ref $answer eq 'HASH' && $answer->{'ok'};
	my ($hres) = eval {
		&subs::peer_hop_call($rm, {
			method => 'POST',
			path => '/manager/agent_tools/landing_queue_peer',
			params => $params,
			timeout => 8,
		})
	};
	$answer = ($hres && eval { $hres->is_success }) ? eval { decode_json($hres->body || '') } : undef;
	return (ref $answer eq 'HASH' && $answer->{'ok'}) ? 1 : 0;
}

# Store a summary snapshot the landing authority pushed here. The shaped rows
# are already safe to serve; the cache is marked remote so this machine's
# summary route paints them at once and its pid liveness stays the authority's.
sub land_queue_peer_accept {
	my ($snap, $source, $path) = @_;
	return { ok => 0, error => 'no landing snapshot' } unless ref $snap eq 'HASH';
	return { ok => 0, error => 'not a landing snapshot' }
		unless $snap->{'ok'} && ref $snap->{'counts'} eq 'HASH';
	$snap = { %{$snap} };
	$snap->{'source'} = 'remote';
	$snap->{'fetched_at'} = time;
	my $auth = ref $snap->{'authority'} eq 'HASH' ? $snap->{'authority'} : {};
	$snap->{'authority'} = { %{$auth}, local => 0, signatorial => ($auth->{'signatorial'} || $source || '') };
	my $prev = &land_queue_stamp_read($path);
	my $prev_structure = ref $prev eq 'HASH' ? ($prev->{'structure'} // '') : '';
	my $prev_source = ref $prev eq 'HASH' ? ($prev->{'source'} // '') : '';
	my $structure = &land_queue_structure_signature($snap);
	my $structural = (!length $prev_structure || $prev_structure ne $structure
		|| $prev_source ne 'remote') ? 1 : 0;
	my $sig = &land_queue_signature($snap);
	return { ok => 0, error => 'could not store the landing queue' }
		unless &land_queue_cache_write($snap, $sig, $path);
	return { ok => 1, signature => $sig, structural => $structural };
}

# The few bytes a quick tick needs beside the snapshot: which queue
# directory, its mtime, the signature and the counts. A tick on an unchanged
# queue reads this instead of decoding the megabyte of history the card pages
# through on demand - 3,800 tickets made that decode ~400 ms of CPU every
# thirty seconds (measured 2026-12-17). The full cache is still read when the
# directory moves and when a route actually asks for the history.
sub land_queue_stamp_path {
	my ($path) = @_;
	$path = &land_queue_cache_path($path);
	return $path . '.stamp';
}

sub land_queue_stamp_read {
	my ($path) = @_;
	open(my $fh, '<:raw', &land_queue_stamp_path($path)) or return undef;
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $stamp = eval { decode_json($raw) };
	return ref $stamp eq 'HASH' ? $stamp : undef;
}

sub land_queue_stamp_write {
	my ($snap, $signature, $path) = @_;
	return 0 unless ref $snap eq 'HASH';
	my $stamp_path = &land_queue_stamp_path($path);
	my $stamp = {
		dir           => ($snap->{'dir'} || ''),
		dir_mtime     => ($snap->{'dir_mtime'} || 0),
		source        => ($snap->{'source'} || 'local'),
		structure     => &land_queue_structure_signature($snap),
		progress_sig  => (($snap->{'source'} // 'local') eq 'local')
			? &land_queue_progress_signature($snap->{'dir'}) : '',
		signature     => ($signature // &land_queue_signature($snap)),
		fetched_at    => ($snap->{'fetched_at'} || time),
		counts        => ($snap->{'counts'} || {}),
		total         => ($snap->{'total'} || 0),
		history_total => ($snap->{'history_total'} || 0),
	};
	my $json = eval { encode_json($stamp) };
	return 0 unless defined $json;
	my $parent = $stamp_path;
	$parent =~ s{/[^/]+$}{};
	eval { make_path($parent) } if length $parent && !-d $parent;
	my $tmp = "$stamp_path.$$.tmp";
	open(my $fh, '>:raw', $tmp) or return 0;
	print $fh $json;
	close $fh;
	return rename($tmp, $stamp_path) ? 1 : 0;
}

# Does a stamp describe the queue as it is now? Only a local snapshot has a
# meaningful directory mtime; a remote authority's answer is on its own clock.
sub land_queue_stamp_matches {
	my ($stamp, $dir, $mtime) = @_;
	return 0 unless ref $stamp eq 'HASH';
	return 0 unless ($stamp->{'source'} // '') eq 'local';
	return 0 unless defined $dir && length $dir && ($stamp->{'dir'} // '') eq $dir;
	return (($stamp->{'dir_mtime'} // -1) == ($mtime // 0)) ? 1 : 0;
}

sub land_queue_cache_read {
	my ($path) = @_;
	$path = &land_queue_cache_path($path);
	return undef unless defined $path && -e $path;
	open(my $fh, '<:raw', $path) or return undef;
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $data = eval { decode_json($raw) };
	return ref $data eq 'HASH' ? $data : undef;
}

sub land_queue_cache_write {
	my ($snap, $signature, $path) = @_;
	return 0 unless ref $snap eq 'HASH';
	$path = &land_queue_cache_path($path);
	my ($dir) = $path =~ m{^(.*)/[^/]+$};
	eval { make_path($dir) } if defined $dir && length $dir && !-d $dir;
	$signature = &land_queue_signature($snap) unless defined $signature && length $signature;
	my $cache = {
		signature   => $signature,
		generated_at => ($snap->{'generated_at'} || time),
		fetched_at  => ($snap->{'fetched_at'} || time),
		source      => ($snap->{'source'} || 'local'),
		authority   => $snap->{'authority'},
		dir         => ($snap->{'dir'} || ''),
		dir_mtime   => ($snap->{'dir_mtime'} || 0),
		snapshot    => $snap,
	};
	my $json = eval { encode_json($cache) };
	return 0 unless defined $json;
	my $tmp = "$path.$$.tmp";
	open(my $fh, '>:raw', $tmp) or return 0;
	print $fh $json;
	close $fh;
	my $ok = rename($tmp, $path) ? 1 : 0;
	&land_queue_summary_write($snap, $path) if $ok;
	&land_queue_stamp_write($snap, $signature, $path) if $ok;
	return $ok;
}

# A summary request (the card's thirty-second refresh, or a peer asking the
# same) needs the counts, the live rows and the last few finished ones - never
# the megabyte of history. Reading the full cache still decodes every ticket,
# so this sidecar is written beside it from the same snapshot. A summary then
# stays a few kilobytes even when thousands of tickets have landed.
# `land_queue_summary_cached` trusts it only for a local queue on the directory
# mtime it was built from; anything else falls back to the full snapshot.
sub land_queue_summary_path {
	my ($path) = @_;
	$path = &land_queue_cache_path($path);
	return $path . '.summary';
}

sub land_queue_summary_read {
	my ($path) = @_;
	open(my $fh, '<:raw', &land_queue_summary_path($path)) or return undef;
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $summary = eval { decode_json($raw) };
	return ref $summary eq 'HASH' ? $summary : undef;
}

sub land_queue_summary_write {
	my ($snap, $path) = @_;
	return 0 unless ref $snap eq 'HASH';
	my $summary = &land_queue_summary($snap);
	$summary->{'fetched_at'} = ($snap->{'fetched_at'} || time);
	$summary->{'authority'} = $snap->{'authority'}
		if ref $snap->{'authority'} eq 'HASH';
	my $json = eval { encode_json($summary) };
	return 0 unless defined $json;
	my $summary_path = &land_queue_summary_path($path);
	my ($dir) = $summary_path =~ m{^(.*)/[^/]+$};
	eval { make_path($dir) } if defined $dir && length $dir && !-d $dir;
	my $tmp = "$summary_path.$$.tmp";
	open(my $fh, '>:raw', $tmp) or return 0;
	print $fh $json;
	close $fh;
	return rename($tmp, $summary_path) ? 1 : 0;
}

sub land_queue_summary_cached {
	my ($path, $dir, $mtime) = @_;
	my $summary = &land_queue_summary_read($path);
	return undef unless ref $summary eq 'HASH';
	return undef unless ($summary->{'source'} // '') eq 'local';
	return undef unless defined $dir && length $dir && ($summary->{'dir'} // '') eq $dir;
	return undef unless (($summary->{'dir_mtime'} // -1) == ($mtime // 0));
	# The cached rows carry the pid liveness of the build; re-check it here like
	# every other summary, or a coordinator that died mid-suite would read alive
	# for as long as the queue directory stays still.
	return &land_queue_summary($summary);
}

# The quick watcher. On the QA machine it reads the local queue and writes the
# snapshot; on every other computer or server it asks the QA machine over the
# signed rail, at most once every 25 seconds (the authority pushes changes to
# machines whose IDE Land pane is open). A changed queue sends the local
# "changed" nudge, and on the QA machine it also relays the summary to those
# target screens over the signed peer rail. That is the house broadcast without
# a frame flood.
my %_land_watch_sent;

# Relay the shaped summary to the target screens (IDE Land open), skipping a
# target that already has this signature. Returns how many relays were sent.
my $_land_watch_relay = sub {
	my ($snap, $signature, $self, $opts) = @_;
	return 0 unless ref $snap eq 'HASH';
	my $targets = (ref $opts->{'targets'} eq 'ARRAY') ? $opts->{'targets'} : &land_queue_watch_targets(self => $self);
	my %is_target = map { ($_ => 1) } grep { defined && length } @{$targets};
	delete $_land_watch_sent{$_} for grep { !$is_target{$_} } keys %_land_watch_sent;
	my $send = ref $opts->{'send'} eq 'CODE' ? $opts->{'send'} : \&land_queue_relay_post;
	my $snapshot_json = JSON::PP->new->utf8->canonical->encode($snap);
	my $sent = 0;
	for my $target ( sort keys %is_target ) {
		next if exists $_land_watch_sent{$target} && $_land_watch_sent{$target} eq $signature;
		my $ok = $send->($target, {
			signatorial => $self,
			source_signatorial => $self,
			snapshot => $snapshot_json,
			signature => $signature,
		});
		if ($ok) { $_land_watch_sent{$target} = $signature; $sent++; }
	}
	return $sent;
};

sub land_queue_watch_tick {
	my (%opts) = @_;
	my $kind = eval { &device_setter() } // '';
	return 'land queue: not a computer or server' unless &qa_device_kind_eligible($kind);
	my $authority = &land_queue_authority();
	return 'land queue: ' . ($authority->{'error'} || 'no authority') unless $authority->{'ok'};
	# Only the designated coding box (the QA nightly / landing authority) owns
	# the queue. Every other machine is served by its signed push, so it skips
	# the watcher instead of polling the authority.
	return 'land queue: not the coding box' unless $authority->{'local'};
	my $self = defined $opts{'self'} ? $opts{'self'} : (eval { &subs::signatorial_designer() } || '');
	my $house = ref $opts{'house'} eq 'HASH' ? $opts{'house'} : (eval { &subs::workspace_house_read() } || {});
	my %gate = (self => $self, house => $house);
	my $targets = ref $opts{'targets'} eq 'ARRAY' ? $opts{'targets'} : &land_queue_watch_targets(%gate);
	my $local_view = exists $opts{'local_view'} ? ($opts{'local_view'} ? 1 : 0)
		: $_land_self_view->(%gate);
	# Only run while the IDE Land pane is in view somewhere (this machine or a
	# target); an open pane later gets the current summary on the next tick.
	return 'land queue: not in view' unless $local_view || (ref $targets eq 'ARRAY' && @{$targets});
	$opts{'targets'} = $targets;

	# The stamp is the small change record: previous signature, source and mtime
	# without decoding the megabyte snapshot cache on either path.
	my $stamp = &land_queue_stamp_read();
	my $snap;
	if ($authority->{'local'}) {
		# The directory's mtime is the change signal, and the stamp carries the
		# signature it produced. When it matches, check the tiny test-progress
		# sidecar too: a suite reports progress without touching the queue
		# directory. An unchanged queue and progress need no rebuild.
		my $dir = &land_queue_dir();
		my $mtime = (defined $dir && length $dir) ? ((stat($dir))[9] // 0) : 0;
		my $progress_sig = &land_queue_progress_signature($dir);
		my $stamp_matches = &land_queue_stamp_matches($stamp, $dir, $mtime);
		if ($stamp_matches
			&& (($stamp->{'progress_sig'} // '') eq $progress_sig)) {
			# The queue is quiet, but a screen may have just opened Land: the
			# small sidecar already says what is live, so a new target gets
			# the current summary without rebuilding the snapshot.
			my $sent = 0;
			my $summary = &land_queue_summary_cached(undef, $dir, $mtime);
			if (ref $summary eq 'HASH') {
				my $self = defined $opts{'self'} ? $opts{'self'} : (eval { &subs::signatorial_designer() } || '');
				$sent = $_land_watch_relay->($summary, ($stamp->{'signature'} // ''), $self, \%opts);
			}
			my $counts = $stamp->{'counts'} || {};
			my $live = ($counts->{'queued'} // 0) + ($counts->{'running'} // 0);
			return 'land queue: ' . $live . ' live, unchanged' . ($sent ? ', sent to ' . $sent : '');
		}
		if ($stamp_matches) {
			# Only the suite progress moved: reuse the summary sidecar instead
			# of decoding the whole queue for a counter.
			my $summary = &land_queue_summary_cached(undef, $dir, $mtime);
			if (ref $summary eq 'HASH') {
				$snap = $summary;
				$snap->{'summary_only'} = 1;
			}
		}
		# The stamp proved the queue moved. Build only the summary rows (counts,
		# live, recent) and refresh the cache/stamp; the history is rebuilt on
		# demand by a route that actually pages through it.
		$snap = &land_queue_snapshot({ cache => 1, summary => 1, refresh => 1 })
			unless ref $snap eq 'HASH';
	}
	return 'land queue: ' . ($snap->{'error'} || 'no answer')
		unless ref $snap eq 'HASH' && $snap->{'ok'};

	$snap->{'authority'} = $authority;
	$snap->{'source'} = $authority->{'local'} ? 'local' : 'remote';
	&land_queue_apply_progress($snap);
	$snap->{'fetched_at'} = time;
	my $signature = &land_queue_signature($snap);
	my $structure = &land_queue_structure_signature($snap);
	my $previous = ref $stamp eq 'HASH' ? $stamp : undef;
	my $previous_mtime = $previous ? ($previous->{'dir_mtime'} // -1) : -1;
	my $previous_structure = $previous ? ($previous->{'structure'} // '') : '';
	my $changed = !$previous
		|| (($previous->{'signature'} // '') ne $signature)
		|| (($previous->{'source'} // '') ne $snap->{'source'});
	my $structural = !$previous || !length $previous_structure
		|| $previous_structure ne $structure
		|| (($previous->{'source'} // '') ne $snap->{'source'});
	my $needs_write = $changed
		|| ($authority->{'local'} && ($previous_mtime != ($snap->{'dir_mtime'} // -2)));
	&land_queue_cache_write($snap, $signature) if $needs_write;
	# A quiet remote read still advances the throttle stamp, and a local tick
	# whose progress record was cleared settles its stamp without a nudge.
	&land_queue_stamp_write($snap, $signature) if !$needs_write;
	if ($changed) {
		my $progress = &land_queue_progress_frame($snap);
		if ($structural) {
			eval { &Websocket::send('tab', { land_queue => 'changed',
				($progress ? %$progress : ()) }) };
		}
		elsif ($progress) {
			# Only the suite counter moved: push the new row data and leave
			# the rest of the card alone (no summary re-fetch).
			eval { &Websocket::send('tab', $progress) };
		}
		else {
			eval { &Websocket::send('tab', { land_queue => 'changed' }) };
		}
	}
	# The QA machine pushes the summary to machines whose IDE Land pane is
	# open; a target receives the fresh snapshot on its own signed rail and
	# nudges its tabs, so the laptop does not wait out the fallback poll.
	my $sent = 0;
	if ($authority->{'local'}) {
		$sent = $_land_watch_relay->($snap, $signature, $self, \%opts);
	}

	my $counts = $snap->{'counts'} || {};
	my $live = ($counts->{'queued'} // 0) + ($counts->{'running'} // 0);
	return 'land queue: ' . $live . ' live, '
		. ($changed ? 'changed' : 'unchanged')
		. ($sent ? ', sent to ' . $sent : '');
}

1;
