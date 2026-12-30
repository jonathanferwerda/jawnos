#!/usr/bin/perl
package subs;

# Loiter: the pure-core rules behind the MCP jawnos_loiter tool.
# scripts/agent_write_mcp.pl requires this file directly (no house boot) the
# way it requires Domain/McpSurvey.pm and Domain/ClaimMessages.pm; the house
# loads it through lib/JawnOS/Domain/Loader.pm so tests can call the rules
# without a server process.
#
# The tool waits for one condition instead of ending the agent's turn: a new
# claim/team message for the thread, a landing ticket verdict, a file change or
# finish, or a clock time. This module holds the parsing and comparison rules -
# durations, absolute times, landing ticket lookup and terminal states, file
# signatures - so the wait loop and its tests agree on what each condition
# means. No house boot and no writes.
use strict;
use warnings;
use utf8;

use JSON::PP ();
use Time::HiRes ();
use Time::Local ();

# A duration: a bare number of seconds or one or more <number><unit> parts
# (s, m, h, d), e.g. 90s, 5m, 1h30m. Returns whole seconds, or undef for an
# invalid value. Pure.
sub loiter_parse_duration {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && length "$v";
	my $s = "$v";
	$s =~ s/^\s+|\s+$//g;
	return undef unless length $s;
	return int($s + 0) if $s =~ /^\d+(?:\.\d+)?$/;
	my %mult = ( s => 1, m => 60, h => 3600, d => 86400 );
	my ($total, $any, $pos) = (0, 0, 0);
	while ($s =~ /\G\s*(\d+(?:\.\d+)?)\s*([smhd])/gci) {
		my ($n, $u) = (0 + $1, lc $2);
		$total += $n * $mult{$u};
		$pos = pos($s);
		$any = 1;
	}
	return undef unless $any && substr($s, $pos) =~ /^\s*$/;
	return int($total + 0.5);
}

# Parse an absolute time given as `at`: epoch seconds or milliseconds, an ISO
# 8601 timestamp (with Z or a +HH:MM/-HH:MM offset, or with no offset to read
# in the house zone), a date-only YYYY-MM-DD or a bare HH:MM[:SS]. Returns
# { ok => 1, epoch => SECONDS } when the value is zone-independent, or
# { ok => 1, is_local => 1, local => { year?, month?, mday?, hour, minute,
# second }, time_only => 0/1 } for a house-local value the server converts
# with its zone. Pure.
sub loiter_parse_at {
	my ($v) = @_;
	return { ok => 0, error => 'at must be a time string or an epoch number' }
		unless defined $v && !ref $v && length "$v";
	my $s = "$v";
	$s =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'at must be a non-empty time' } unless length $s;
	if ($s =~ /^-?\d+(?:\.\d+)?$/) {
		my $n = 0 + $s;
		$n = $n / 1000 if abs($n) >= 1e12;
		return { ok => 1, epoch => $n, is_local => 0 };
	}
	if ($s =~ /^(\d{4})-(\d{2})-(\d{2})(?:[Tt ](\d{2}):(\d{2})(?::(\d{2})(?:\.\d+)?)?)?\s*(Z|z|[+-]\d{2}:?\d{2})?$/) {
		my ($Y, $M, $D) = (int($1), int($2), int($3));
		my $h = defined $4 && length $4 ? int($4) : 0;
		my $m = defined $5 && length $5 ? int($5) : 0;
		my $sec = defined $6 && length $6 ? int($6) : 0;
		my $tz = $7;
		return { ok => 0, error => 'at has an invalid date or time' }
			unless $M >= 1 && $M <= 12 && $D >= 1 && $D <= 31
				&& $h <= 23 && $m <= 59 && $sec <= 60;
		if (defined $tz && length $tz) {
			my $off = 0;
			if ($tz =~ /^[Zz]$/) {
				$off = 0;
			}
			elsif ($tz =~ /^([+-])(\d{2}):?(\d{2})$/) {
				my $zh = int($2);
				my $zm = int($3);
				return { ok => 0, error => 'at has an invalid timezone offset' }
					if $zh > 23 || $zm > 59;
				$off = ($1 eq '-' ? -1 : 1) * ($zh * 3600 + $zm * 60);
			}
			else {
				return { ok => 0, error => 'at has an invalid timezone offset' };
			}
			my $e = eval { Time::Local::timegm($sec, $m, $h, $D, $M - 1, $Y - 1900) };
			return { ok => 0, error => 'at is not a valid calendar time' } unless defined $e;
			return { ok => 1, epoch => $e - $off, is_local => 0 };
		}
		return {
			ok => 1, is_local => 1, time_only => 0,
			local => {
				year => $Y, month => $M, mday => $D,
				hour => $h, minute => $m, second => $sec,
			},
		};
	}
	if ($s =~ /^(\d{1,2}):(\d{2})(?::(\d{2}))?$/) {
		my $h = int($1);
		my $m = int($2);
		my $sec = defined $3 && length $3 ? int($3) : 0;
		return { ok => 0, error => 'at has an invalid time' }
			unless $h <= 23 && $m <= 59 && $sec <= 60;
		return {
			ok => 1, is_local => 1, time_only => 1,
			local => { hour => $h, minute => $m, second => $sec },
		};
	}
	return { ok => 0, error => 'at must be an epoch, an ISO time (2026-12-28T22:30:00Z), YYYY-MM-DD HH:MM or HH:MM' };
}

# Landing ticket states: queued and running are live; the rest are terminal
# and never retried. Pure.
sub loiter_landing_terminal {
	my ($state) = @_;
	return 0 unless defined $state && !ref $state;
	my $s = lc "$state";
	return ($s eq 'landed' || $s eq 'refused' || $s eq 'blocked' || $s eq 'superseded') ? 1 : 0;
}

# A file's identity for change detection: inode, size and mtime (fractional
# mtime where the filesystem reports it). Returns undef when absent. Pure I/O.
sub loiter_file_signature {
	my ($path) = @_;
	return undef unless defined $path && length $path;
	my @st = Time::HiRes::stat($path);
	return undef unless @st;
	return {
		dev => 0 + $st[0], ino => 0 + $st[1],
		size => 0 + $st[7], mtime => 0 + $st[9],
	};
}

# Whether two file signatures are the same file state; two absent files match,
# a present and an absent file do not. Pure.
sub loiter_file_sig_equal {
	my ($a, $b) = @_;
	return 1 if !defined $a && !defined $b;
	return 0 unless ref $a eq 'HASH' && ref $b eq 'HASH';
	return 0 unless ($a->{'ino'} // -1) == ($b->{'ino'} // -2);
	return 0 unless ($a->{'size'} // -1) == ($b->{'size'} // -2);
	return sprintf('%.6f', $a->{'mtime'} // 0) eq sprintf('%.6f', $b->{'mtime'} // 0) ? 1 : 0;
}

# Evaluate a file condition. mode is changed (the file appeared, disappeared or
# changed state since $start), exists (the file is there) or finish (the file is
# there and unchanged for $quiet seconds: its mtime and the caller's last
# observed change are both old enough). Returns (done, why). Pure.
sub loiter_file_done {
	my ($mode, $start, $cur, $now, $quiet, $changed_at) = @_;
	return (0, '') unless defined $mode && length $mode;
	if ($mode eq 'exists') {
		return (defined $cur ? (1, 'exists') : (0, ''));
	}
	if ($mode eq 'changed') {
		return (loiter_file_sig_equal($start, $cur) ? (0, '') : (1, defined $cur ? 'changed' : 'removed'));
	}
	if ($mode eq 'finish') {
		return (0, '') unless ref $cur eq 'HASH';
		my $m = defined $cur->{'mtime'} ? 0 + $cur->{'mtime'} : 0;
		my $t = defined $changed_at ? 0 + $changed_at : $m;
		$t = $m if $m > $t;
		$t = $now if $t > $now;
		my $q = (defined $quiet && !ref $quiet && "$quiet" =~ /^\d+(?:\.\d+)?$/) ? 0 + $quiet : 0;
		return (($now - $t) >= $q) ? (1, 'finished') : (0, '');
	}
	return (0, '');
}

sub loiter_idx_unescape {
	my ($s) = @_;
	$s = '' unless defined $s;
	return $s if index($s, '\\') < 0;
	$s =~ s/\\([\\tnr])/$1 eq 't' ? "\t" : $1 eq 'n' ? "\n" : $1 eq 'r' ? "\r" : '\\'/ge;
	return $s;
}

sub loiter_read_json {
	my ($path) = @_;
	return undef unless defined $path && length $path && -f $path;
	open(my $fh, '<:raw', $path) or return undef;
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $d = eval { JSON::PP->new->utf8->decode(defined $raw ? $raw : '') };
	return ref $d eq 'HASH' ? $d : undef;
}

# The landing queue's summary index (<queue>.index, header landq/2). Returns
# { mtime => DIR_MTIME_STAMP, rows => { id => { sig, id, state, branch,
# submitted_at, mtime, size } } } or undef when absent or unreadable. Pure
# read; the caller compares mtime with the queue directory's own mtime.
sub loiter_landing_index {
	my ($dir) = @_;
	return undef unless defined $dir && length $dir && -f "$dir.index";
	open(my $fh, '<:raw', "$dir.index") or return undef;
	local $/;
	my $text = <$fh>;
	close $fh;
	return undef unless defined $text && length $text;
	my @lines = split /\n/, $text;
	my $head = shift @lines;
	my ($tag, $ver, $mtime) = split /\t/, (defined $head ? $head : '');
	return undef unless (defined $tag && $tag eq 'landq') && (defined $ver && $ver eq '2');
	my %rows;
	for my $line (@lines) {
		next unless length $line;
		my @f = split /\t/, $line, -1;
		next unless @f >= 6 && $f[0] =~ /^\d+$/;
		my $mt = defined $f[4] ? $f[4] : '0';
		my $size = (defined $f[5] && $f[5] =~ /^-?\d+$/) ? int($f[5]) : -1;
		my $submitted = (defined $f[2] && $f[2] =~ /^\d+$/) ? int($f[2]) : 0;
		$rows{$f[0]} = {
			sig => "$mt:$size",
			id => $f[0],
			state => (defined $f[1] && length $f[1]) ? $f[1] : 'queued',
			branch => loiter_idx_unescape($f[3]),
			submitted_at => $submitted,
			mtime => $mt,
			size => $size,
		};
	}
	return { mtime => (defined $mtime ? $mtime : '0'), rows => \%rows };
}

# Look up a landing ticket by padded ticket id or by branch. By branch the
# newest ticket for that branch wins (submitted_at, then id), matching
# land_status: an older landed ticket must not hide a newer refusal. The queue
# index answers a fresh lookup; when it is missing or stale the directory is
# reconciled, keeping unchanged rows from $cache->{'rows'} so a 0.5 s poll does
# not re-read every ticket. Returns the decoded ticket hash (with state) or
# undef when the queue/ticket is not there yet. $cache is a caller-owned hash.
sub loiter_landing_lookup {
	my ($dir, $id, $branch, $cache) = @_;
	return undef unless defined $dir && length $dir && -d $dir;
	$cache = {} unless ref $cache eq 'HASH';
	$cache->{'rows'} = {} unless ref $cache->{'rows'} eq 'HASH';
	$cache->{'id'} = {} unless ref $cache->{'id'} eq 'HASH';
	if (defined $id && !ref $id && length "$id") {
		my $tid = "$id";
		$tid = sprintf('%08d', $tid) if $tid =~ /^\d+$/ && length($tid) < 8;
		my $path = "$dir/$tid.json";
		return undef unless -f $path;
		my @st = Time::HiRes::stat($path);
		return undef unless @st;
		my $sig = sprintf('%.6f', $st[9]) . ':' . $st[7];
		my $c = $cache->{'id'}{$tid};
		if (ref $c eq 'HASH' && ($c->{'sig'} // '') eq $sig && ref $c->{'ticket'} eq 'HASH') {
			return $c->{'ticket'};
		}
		my $t = loiter_read_json($path);
		return undef unless ref $t eq 'HASH';
		$cache->{'id'}{$tid} = { sig => $sig, ticket => $t };
		return $t;
	}
	return undef unless defined $branch && !ref $branch && length $branch;
	my @dst = Time::HiRes::stat($dir);
	return undef unless @dst;
	my $dsig = sprintf('%.6f', $dst[9]);
	my $idx = loiter_landing_index($dir);
	my $rows;
	if (ref $idx eq 'HASH' && ($idx->{'mtime'} // '') eq $dsig) {
		$rows = $idx->{'rows'};
	}
	else {
		my $base = ref $idx eq 'HASH' ? $idx->{'rows'} : $cache->{'rows'};
		$base = {} unless ref $base eq 'HASH';
		my %next;
		if (opendir(my $dh, $dir)) {
			my @names = grep { /^\d+\.json$/ } readdir($dh);
			closedir $dh;
			for my $name (@names) {
				my ($fid) = $name =~ /^(\d+)\.json$/;
				next unless defined $fid && length $fid;
				my $path = "$dir/$name";
				my @st = Time::HiRes::stat($path);
				next unless @st;
				my $sig = sprintf('%.6f', $st[9]) . ':' . $st[7];
				my $prev = ref $base->{$fid} eq 'HASH' ? $base->{$fid} : undef;
				if ($prev && ($prev->{'sig'} // '') eq $sig && length($prev->{'state'} // '')) {
					$next{$fid} = $prev;
					next;
				}
				my $t = loiter_read_json($path);
				next unless ref $t eq 'HASH';
				$next{$fid} = {
					sig => $sig,
					id => (defined $t->{'id'} && !ref $t->{'id'} && length "$t->{'id'}" ? "$t->{'id'}" : $fid),
					state => (defined $t->{'state'} && !ref $t->{'state'} && length "$t->{'state'}" ? "$t->{'state'}" : 'queued'),
					branch => (defined $t->{'branch'} && !ref $t->{'branch'} ? "$t->{'branch'}" : ''),
					submitted_at => (defined $t->{'submitted_at'} && !ref $t->{'submitted_at'} && "$t->{'submitted_at'}" =~ /^\d+$/ ? int($t->{'submitted_at'}) : 0),
				};
			}
			$cache->{'rows'} = \%next;
			$rows = \%next;
		}
		else {
			$rows = $base;
		}
	}
	my @cand = sort {
		($b->{'submitted_at'} // 0) <=> ($a->{'submitted_at'} // 0)
			|| (($b->{'id'} // '') cmp ($a->{'id'} // ''))
	} grep { ref $_ eq 'HASH' && ($_->{'branch'} // '') eq $branch } values %$rows;
	return undef unless @cand;
	my $row = $cand[0];
	my $t = loiter_read_json("$dir/$row->{'id'}.json");
	if (ref $t eq 'HASH') {
		$t->{'state'} = $row->{'state'} if !defined $t->{'state'} || !length "$t->{'state'}";
		return $t;
	}
	return { id => $row->{'id'}, state => $row->{'state'}, branch => $row->{'branch'} };
}

# Normalise a job-board id: strip whitespace/leading '#' and leading zeros, and
# pad a short numeric id to the board's 8 digits (an over-padded 000000050 names
# 00000050). Returns '' for a non-id. Pure.
sub loiter_job_pad {
	my ($id) = @_;
	return '' unless defined $id && !ref $id;
	my $s = "$id";
	$s =~ s/^\s+|\s+$//g;
	$s =~ s/^#//;
	return '' unless $s =~ /^\d{1,12}$/;
	$s =~ s/^0+(?=\d)//;
	$s = sprintf('%08d', $s) if length($s) < 8;
	return $s;
}

# Parse a job status filter: one or more comma/space separated states (open,
# claimed, planning, building, testing, done) or an alias (active, assigned,
# in_progress, started, finished/complete/completed/terminal/closed, any/all).
# An empty value uses $default. Returns { ok => 1, statuses => {...}, text =>
# 'claimed,planning,building,testing' } or { ok => 0, error => ... }. Pure.
sub loiter_job_status_spec {
	my ($spec, $default) = @_;
	my $s = defined $spec && !ref $spec ? lc "$spec" : '';
	$s =~ s/^\s+|\s+$//g;
	if (!length $s) {
		my $d = defined $default && !ref $default ? lc "$default" : 'done';
		$d =~ s/^\s+|\s+$//g;
		$s = length $d ? $d : 'done';
	}
	my %known = map { $_ => 1 } qw(open claimed planning building testing done);
	my %alias = (
		active => 'open,claimed,planning,building,testing',
		assigned => 'claimed,planning,building,testing',
		in_progress => 'claimed,planning,building,testing',
		started => 'planning,building,testing',
		finished => 'done', complete => 'done', completed => 'done',
		terminal => 'done', closed => 'done',
	);
	my %want;
	for my $tok (split /[\s,]+/, $s) {
		next unless length $tok;
		if ($tok eq 'any' || $tok eq 'all') {
			$want{$_} = 1 for keys %known;
			next;
		}
		if (exists $alias{$tok}) {
			$want{$_} = 1 for split /,/, $alias{$tok};
			next;
		}
		return { ok => 0, error => "status must be open, claimed, planning, building, testing, done, active, assigned, in_progress or any (got '$tok')" }
			unless $known{$tok};
		$want{$tok} = 1;
	}
	return { ok => 0, error => 'status must name at least one status' } unless %want;
	my @order = qw(open claimed planning building testing done);
	return { ok => 1, statuses => \%want, text => join(',', grep { $want{$_} } @order) };
}

# Whether a job status matches a status filter hashref or a spec string. Pure.
sub loiter_job_status_match {
	my ($status, $want) = @_;
	return 0 unless defined $status && !ref $status;
	my $s = lc "$status";
	$s =~ s/^\s+|\s+$//g;
	$s = 'open' unless length $s;
	if (ref $want eq 'HASH') {
		return $want->{$s} ? 1 : 0;
	}
	my $spec = loiter_job_status_spec($want, 'done');
	return 0 unless $spec->{'ok'};
	return $spec->{'statuses'}{$s} ? 1 : 0;
}

# Ids of the board jobs that already count as assigned to the agent when an
# assignment wait starts: the status fits the wait's filter and $match->(claimed_by)
# says the row is the agent's. A wait checks this snapshot so it never returns
# the job the agent is already on at 0s; only a job that becomes assigned after
# the wait begins wakes it. Pure.
sub loiter_job_snapshot {
	my ($rows, $want, $match) = @_;
	return {} unless ref $rows eq 'ARRAY' && ref $match eq 'CODE';
	my %ids;
	for my $r (@$rows) {
		next unless ref $r eq 'HASH';
		my $id = defined $r->{'id'} && !ref $r->{'id'} ? "$r->{'id'}" : '';
		next unless length $id;
		next unless &loiter_job_status_match($r->{'status'}, $want);
		my $cb = defined $r->{'claimed_by'} && !ref $r->{'claimed_by'} ? "$r->{'claimed_by'}" : '';
		next unless length $cb;
		next unless $match->($cb);
		$ids{$id} = 1;
	}
	return \%ids;
}

# Read one job-board job by id, cached by the file's mtime and size. Returns
# the decoded job hash or undef when the job is not there yet. Pure I/O.
sub loiter_job_lookup {
	my ($dir, $id, $cache) = @_;
	return undef unless defined $dir && length $dir && -d $dir;
	my $jid = loiter_job_pad($id);
	return undef unless length $jid;
	$cache = {} unless ref $cache eq 'HASH';
	$cache->{'by_id'} = {} unless ref $cache->{'by_id'} eq 'HASH';
	my $path = "$dir/$jid.json";
	return undef unless -f $path;
	my @st = Time::HiRes::stat($path);
	return undef unless @st;
	my $sig = sprintf('%.6f', $st[9]) . ':' . $st[7];
	my $c = $cache->{'by_id'}{$jid};
	if (ref $c eq 'HASH' && ($c->{'sig'} // '') eq $sig && ref $c->{'job'} eq 'HASH') {
		return $c->{'job'};
	}
	my $j = loiter_read_json($path);
	return undef unless ref $j eq 'HASH';
	$cache->{'by_id'}{$jid} = { sig => $sig, job => $j };
	return $j;
}

# Summaries of every job on the board, newest updated first, reconciled from
# $cache->{'rows'} so a poll after one job write re-reads only the changed job.
# The directory mtime guards a repeat scan. Pure I/O.
sub loiter_job_scan {
	my ($dir, $cache) = @_;
	return [] unless defined $dir && length $dir && -d $dir;
	$cache = {} unless ref $cache eq 'HASH';
	$cache->{'rows'} = {} unless ref $cache->{'rows'} eq 'HASH';
	my @dst = Time::HiRes::stat($dir);
	return [] unless @dst;
	my $dsig = sprintf('%.6f', $dst[9]);
	if (defined $cache->{'dir_sig'} && $cache->{'dir_sig'} eq $dsig && ref $cache->{'list'} eq 'ARRAY') {
		return $cache->{'list'};
	}
	my %rows;
	if (opendir(my $dh, $dir)) {
		my @names = grep { /^\d+\.json$/ } readdir($dh);
		closedir $dh;
		for my $name (@names) {
			my ($fid) = $name =~ /^(\d+)\.json$/;
			next unless defined $fid && length $fid;
			my $path = "$dir/$name";
			my @st = Time::HiRes::stat($path);
			next unless @st;
			my $sig = sprintf('%.6f', $st[9]) . ':' . $st[7];
			my $prev = $cache->{'rows'}{$fid};
			if (ref $prev eq 'HASH' && ($prev->{'sig'} // '') eq $sig) {
				$rows{$fid} = $prev;
				next;
			}
			my $j = loiter_read_json($path);
			next unless ref $j eq 'HASH';
			$rows{$fid} = {
				sig => $sig,
				id => (defined $j->{'id'} && !ref $j->{'id'} && length "$j->{'id'}" ? "$j->{'id'}" : $fid),
				title => (defined $j->{'title'} && !ref $j->{'title'} ? "$j->{'title'}" : ''),
				status => (defined $j->{'status'} && !ref $j->{'status'} && length "$j->{'status'}" ? lc "$j->{'status'}" : 'open'),
				claimed_by => (defined $j->{'claimed_by'} && !ref $j->{'claimed_by'} ? "$j->{'claimed_by'}" : ''),
				claim_id => (defined $j->{'claim_id'} && !ref $j->{'claim_id'} ? "$j->{'claim_id'}" : ''),
				worktree => (defined $j->{'worktree'} && !ref $j->{'worktree'} ? "$j->{'worktree'}" : ''),
				task => (defined $j->{'task'} && !ref $j->{'task'} ? "$j->{'task'}" : ''),
				updated_at => (defined $j->{'updated_at'} && !ref $j->{'updated_at'} && "$j->{'updated_at'}" =~ /^\d+$/ ? int($j->{'updated_at'}) : 0),
			};
		}
	}
	$cache->{'rows'} = \%rows;
	my @list = sort {
		($b->{'updated_at'} // 0) <=> ($a->{'updated_at'} // 0)
			|| (($b->{'id'} // '') cmp ($a->{'id'} // ''))
	} values %rows;
	$cache->{'dir_sig'} = $dsig;
	$cache->{'list'} = \@list;
	return $cache->{'list'};
}

1;
