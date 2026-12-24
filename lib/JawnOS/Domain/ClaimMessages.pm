package subs;

# ClaimMessages: the pure-core rules behind the claim board's agent messages.
# scripts/agent_write_mcp.pl and the Coding agent (Domain/Coding.pm) both
# deliver an unread high-priority or emergency message on the next tool result.
# This module holds the matching, formatting and delivered-state helpers they
# share, with no house boot: a standalone CLI can require this file the way it
# requires Domain/PrivacyFilter.pm, and the house loads it through
# lib/JawnOS/Domain/Loader.pm.
#
# Priorities:
#   normal     inbox only
#   high       appended once to a targeted recipient's next tool result
#   emergency  appended once to every agent except the sender, whatever `to` says
# A note's recipient match is its `to` (agent id) or the `to_agents` resolved
# when it was sent; an emergency ignores both. Delivered ids are kept per agent
# in <git-common-dir>/agent-claims/delivered/<sha1(agent)>.json.
use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use Digest::SHA ();
use File::Basename qw(dirname);
use Fcntl ();
use IPC::Open3 ();
use JSON::PP ();
use Symbol qw(gensym);

my $JSON = JSON::PP->new->utf8->canonical;

sub claim_message_priority {
	my ($m) = @_;
	return 'normal' unless ref $m eq 'HASH' && defined $m->{'priority'};
	my $p = lc "$m->{'priority'}";
	return $p eq 'emergency' ? 'emergency' : $p eq 'high' ? 'high' : 'normal';
}

sub claim_message_is_piggyback {
	my ($m) = @_;
	my $p = &claim_message_priority($m);
	return ($p eq 'high' || $p eq 'emergency') ? 1 : 0;
}

sub claim_message_matches_agent {
	my ($m, $agent) = @_;
	return 0 unless ref $m eq 'HASH' && defined $agent && length $agent;
	my $p = &claim_message_priority($m);
	if ($p eq 'emergency') {
		return (defined $m->{'from'} && $m->{'from'} eq $agent) ? 0 : 1;
	}
	return 1 if defined $m->{'to'} && $m->{'to'} eq $agent;
	for my $a (@{ ref $m->{'to_agents'} eq 'ARRAY' ? $m->{'to_agents'} : [] }) {
		return 1 if defined $a && $a eq $agent;
	}
	return 0;
}

sub claim_message_age_text {
	my ($sec) = @_;
	$sec = 0 if !defined $sec || $sec < 0;
	$sec = int($sec);
	return "${sec}s" if $sec < 60;
	my $min = int($sec / 60);
	return "${min}m" if $min < 60;
	my $hr = int($min / 60);
	return "${hr}h" if $hr < 48;
	return int($hr / 24) . 'd';
}

sub claim_message_messages_dir {
	my ($common) = @_;
	return '' unless defined $common && length $common;
	return "$common/agent-claims/messages";
}

sub claim_message_delivered_dir {
	my ($common) = @_;
	return '' unless defined $common && length $common;
	return "$common/agent-claims/delivered";
}

sub claim_message_delivered_path {
	my ($delivered_dir, $agent) = @_;
	return '' unless defined $delivered_dir && length $delivered_dir
		&& defined $agent && length $agent;
	return "$delivered_dir/" . Digest::SHA::sha1_hex("$agent") . '.json';
}

sub claim_message_delivered_read {
	my ($path) = @_;
	my %ids;
	return \%ids unless defined $path && length $path && -f $path;
	open(my $fh, '<', $path) or return \%ids;
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $data = eval { $JSON->decode($raw // '') };
	return \%ids unless ref $data eq 'HASH';
	for my $id (keys %$data) {
		$ids{$id} = 1 if $id =~ /^\d+$/;
	}
	return \%ids;
}

sub claim_message_delivered_save {
	my ($path, $ids) = @_;
	return 0 unless defined $path && length $path && ref $ids eq 'ARRAY' && @$ids;
	my $dir = dirname($path);
	unless (-d $dir) {
		require File::Path;
		File::Path::make_path($dir);
	}
	open(my $lk, '>>', "$path.lock") or return 0;
	return 0 unless flock($lk, Fcntl::LOCK_EX());
	my %all;
	if (-f $path) {
		open(my $fh, '<', $path) or do { close $lk; return 0; };
		local $/;
		my $raw = <$fh>;
		close $fh;
		my $data = eval { $JSON->decode($raw // '') };
		%all = %$data if ref $data eq 'HASH';
	}
	my $now = time();
	for my $id (@$ids) {
		next unless defined $id && length $id;
		$all{$id} = $now;
	}
	my $tmp = "$path.$$.tmp";
	my $ok = 0;
	if (open(my $w, '>', $tmp)) {
		print $w $JSON->encode(\%all);
		close $w;
		$ok = rename($tmp, $path) ? 1 : 0;
		unlink($tmp) unless $ok;
	}
	close $lk;
	return $ok;
}

# The compact suffix appended to a tool result (or a Coding observation). The
# caller decides on privacy filtering: the MCP server filters before returning
# to its client, while the Coding agent sends it through the wire filter with
# the rest of the observation.
sub claim_message_suffix {
	my ($msgs) = @_;
	return '' unless ref $msgs eq 'ARRAY' && @$msgs;
	my ($em, $hi) = (0, 0);
	for my $m (@$msgs) {
		my $p = &claim_message_priority($m);
		$em++ if $p eq 'emergency';
		$hi++ if $p eq 'high';
	}
	my $header;
	if ($em && !$hi) {
		$header = @$msgs > 1 ? scalar(@$msgs) . ' unread emergency broadcasts:' : 'EMERGENCY broadcast:';
	}
	elsif ($em) {
		$header = scalar(@$msgs) > 1
			? scalar(@$msgs) . ' unread high-priority/emergency messages:'
			: 'unread high-priority/emergency message:';
	}
	else {
		$header = @$msgs > 1 ? scalar(@$msgs) . ' unread high-priority messages:' : 'unread high-priority message:';
	}
	my @lines = ('', "[claim board] $header");
	for my $m (@$msgs) {
		my $prio = &claim_message_priority($m);
		my $id = defined $m->{'id'} ? $m->{'id'} : '?';
		my $from = defined $m->{'from'} ? $m->{'from'} : '?';
		my $age = &claim_message_age_text(time() - ($m->{'time'} // time()));
		my $text = defined $m->{'text'} ? "$m->{'text'}" : '';
		$text =~ s/\s+/ /g;
		$text = substr($text, 0, 320) . '...' if length $text > 323;
		push @lines, "  #$id" . ($prio eq 'emergency' ? ' [emergency]' : '')
			. " from $from ($age ago): $text";
	}
	push @lines, '  Reply: jawnos_claim message --to <agent> --text "..." (Coding: perl scripts/agent_claim.pl message); all: jawnos_claims action inbox';
	return "\n" . join("\n", @lines);
}

# Read the messages dir and return the unread high-priority/emergency notes for
# this agent that are not in the delivered hash. $opts->{'cache'} (a hash ref)
# keeps parsed entries across calls, so a message file is opened once per run
# or server process; normal-priority notes are cached as skipped.
sub claim_message_unread {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $dir = defined $opts->{'messages_dir'} ? "$opts->{'messages_dir'}" : '';
	my $agent = defined $opts->{'agent'} ? "$opts->{'agent'}" : '';
	return [] unless length $dir && length $agent && -d $dir;
	my $cache = ref $opts->{'cache'} eq 'HASH' ? $opts->{'cache'} : {};
	my $delivered = ref $opts->{'delivered'} eq 'HASH' ? $opts->{'delivered'} : {};
	opendir(my $dh, $dir) or return [];
	my @ids = sort { $a <=> $b } map { /^(\d+)\.json$/ ? $1 : () } readdir($dh);
	closedir $dh;
	@ids = @ids[ -300 .. $#ids ] if @ids > 300;
	my @out;
	for my $id (@ids) {
		my $entry = $cache->{$id};
		if (!defined $entry) {
			open(my $fh, '<', "$dir/$id.json") or next;
			local $/;
			my $raw = <$fh>;
			close $fh;
			$raw = '' unless defined $raw;
			my $m = eval { $JSON->decode($raw) };
			$entry = (ref $m eq 'HASH' && &claim_message_is_piggyback($m)) ? 'H:' . $raw : 'N';
			$cache->{$id} = $entry;
		}
		next unless length $entry > 2 && substr($entry, 0, 2) eq 'H:';
		my $m = eval { $JSON->decode(substr($entry, 2)) };
		next unless ref $m eq 'HASH';
		$m->{'id'} = $id unless defined $m->{'id'} && length $m->{'id'};
		next unless &claim_message_matches_agent($m, $agent);
		next if $delivered->{$id};
		push @out, $m;
	}
	return \@out;
}

# One call for a caller that keeps no delivered state in memory: load this
# agent's delivered ids, select the unread notes, mark them delivered and save.
# Returns an array ref of the notes (possibly empty).
sub claim_message_take {
	my ($opts) = @_;
	my $o = ref $opts eq 'HASH' ? { %$opts } : {};
	my $agent = defined $o->{'agent'} ? "$o->{'agent'}" : '';
	my $ddir = defined $o->{'delivered_dir'} ? "$o->{'delivered_dir'}" : '';
	my $delivered = ref $o->{'delivered'} eq 'HASH' ? $o->{'delivered'} : {};
	my $path = '';
	if (length $ddir && length $agent) {
		$path = &claim_message_delivered_path($ddir, $agent);
		unless ($o->{'skip_load'}) {
			my $have = &claim_message_delivered_read($path);
			$delivered->{$_} = 1 for keys %$have;
		}
	}
	my $msgs = &claim_message_unread({ %$o, delivered => $delivered });
	if (length $path && ref $msgs eq 'ARRAY' && @$msgs) {
		my @ids = map { $_->{'id'} } grep { defined $_->{'id'} } @$msgs;
		for my $id (@ids) { $delivered->{$id} = 1; }
		&claim_message_delivered_save($path, \@ids) if @ids;
	}
	return $msgs;
}

# The git common dir a repo (or any worktree of it) shares, or '' when the
# folder is not a git checkout. The path is absolute; hooks' GIT_* overrides
# are removed so a pre-push hook cannot redirect the read.
sub claim_message_common_dir {
	my ($dir) = @_;
	$dir = defined $dir && length $dir ? "$dir" : '.';
	return '' unless -d $dir;
	my $common = &claim_message_git($dir, 'rev-parse', '--path-format=absolute', '--git-common-dir');
	$common =~ s/^\s+|\s+$//g;
	if (!length $common || $common !~ m{^/}) {
		$common = &claim_message_git($dir, 'rev-parse', '--git-common-dir');
		$common =~ s/^\s+|\s+$//g;
		if (length $common && $common !~ m{^/}) {
			my $cand = "$dir/$common";
			$common = $cand if -d $cand;
		}
	}
	return '' unless length $common;
	my $abs = abs_path($common);
	return defined $abs && length $abs ? $abs : $common;
}

sub claim_message_git {
	my ($dir, @args) = @_;
	local %ENV = %ENV;
	delete @ENV{qw(GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR)};
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { IPC::Open3::open3($in, $out, $err, 'git', '-C', $dir, @args) };
	return '' unless $pid;
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return ($? >> 8) == 0 ? $stdout : '';
}

1;
