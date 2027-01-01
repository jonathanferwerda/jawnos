#!/usr/bin/perl
package subs;

# ClaimMessages: the pure-core rules behind the claim board's agent messages.
# scripts/agent_write_mcp.pl and the Coding agent (Domain/Coding.pm) both
# deliver an unread message on the next tool result. This module holds the
# matching, formatting and delivered-state helpers they share, with no house
# boot: a standalone CLI can require this file the way it requires
# Domain/PrivacyFilter.pm, and the house loads it through
# lib/JawnOS/Domain/Loader.pm.
#
# Priorities:
#   normal     appended once to a targeted recipient's next tool result
#   high       appended once to a targeted recipient's next tool result
#   emergency  appended once to every agent except the sender, whatever `to` says
# A note's recipient match is its `to` (agent id) or the `to_agents` resolved
# when it was sent; an emergency ignores both unless `to` names a team or an
# agent (a team-addressed emergency note reaches only that team's roster).
# Delivered ids are kept per agent
# in <git-common-dir>/agent-claims/delivered/<sha1(agent)>.json.
use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use Encode ();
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
	return ref $m eq 'HASH' ? 1 : 0;
}

# A tool result carries only current notes: a note older than the piggyback
# window (default 12h; JAWNOS_CLAIM_MESSAGE_MAX_AGE overrides, 0 means no age
# cap) is left for inbox, and at most the newest few (default 5;
# JAWNOS_CLAIM_MESSAGE_MAX_SHOWN overrides, 0 means no cap) are rendered. A
# fresh thread otherwise receives every old emergency broadcast on its first
# tool call and burns its context on stale board history.
my $CLAIM_MESSAGE_PIGGYBACK_MAX_AGE = 12 * 3600;
my $CLAIM_MESSAGE_PIGGYBACK_MAX_SHOWN = 5;

sub claim_message_piggyback_max_age {
	my $v = $ENV{'JAWNOS_CLAIM_MESSAGE_MAX_AGE'};
	return int($v) if defined $v && $v =~ /^\d+$/;
	return $CLAIM_MESSAGE_PIGGYBACK_MAX_AGE;
}

sub claim_message_piggyback_max_shown {
	my $v = $ENV{'JAWNOS_CLAIM_MESSAGE_MAX_SHOWN'};
	return int($v) if defined $v && $v =~ /^\d+$/;
	return $CLAIM_MESSAGE_PIGGYBACK_MAX_SHOWN;
}

# Pick the piggyback notes to render: recent ones inside the window, newest
# first, capped at the shown limit. Returns (kept arrayref, hidden count).
sub claim_message_select {
	my ($msgs, $opt) = @_;
	my $o = ref $opt eq 'HASH' ? $opt : {};
	my $now = defined $o->{'now'} ? int($o->{'now'}) : time();
	my $max_age = defined $o->{'max_age'} ? int($o->{'max_age'}) : &claim_message_piggyback_max_age();
	my $limit = defined $o->{'limit'} ? int($o->{'limit'}) : &claim_message_piggyback_max_shown();
	my @recent;
	my $hidden = 0;
	for my $m (@{ ref $msgs eq 'ARRAY' ? $msgs : [] }) {
		next unless ref $m eq 'HASH';
		my $t = $m->{'time'};
		$t = $now unless defined $t && !ref $t && "$t" =~ /^\d+(?:\.\d+)?$/;
		$t = int($t);
		if ($max_age > 0 && ($now - $t) > $max_age) { $hidden++; next; }
		push @recent, [ $t, $m ];
	}
	@recent = sort {
		($b->[0] <=> $a->[0]) || ((($b->[1]{'id'} // '') cmp ($a->[1]{'id'} // '')))
	} @recent;
	if ($limit > 0 && @recent > $limit) {
		$hidden += @recent - $limit;
		@recent = @recent[0 .. $limit - 1];
	}
	return ([ map { $_->[1] } @recent ], $hidden);
}

# Reply statuses a message can carry: ack (seen, no commitment), affirm
# (accepted) and dismiss (declined). Word forms are normalised so a person or
# agent can say accept/approve/yes or decline/reject/no without remembering the
# exact label.
sub claim_message_reply_statuses { return qw(ack affirm dismiss); }

sub claim_message_reply_status {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	my $s = lc "$v";
	$s =~ s/^\s+|\s+$//g;
	return 'ack' if $s eq 'ack' || $s eq 'acknowledge' || $s eq 'acknowledged'
		|| $s eq 'acknowledgement' || $s eq 'acknowledgment';
	return 'affirm' if $s eq 'affirm' || $s eq 'affirmed' || $s eq 'accept'
		|| $s eq 'accepted' || $s eq 'approve' || $s eq 'approved' || $s eq 'yes';
	return 'dismiss' if $s eq 'dismiss' || $s eq 'dismissed' || $s eq 'decline'
		|| $s eq 'declined' || $s eq 'reject' || $s eq 'rejected' || $s eq 'no';
	return '';
}

# An agent id is <runtime>[/<scope>]: the MCP server uses mcp:<client>/<scope>
# and an old or unscoped writer says just mcp:zed; a Coding thread uses
# coding-agent/<scope>. A bare base names every thread of that runtime, so a
# note addressed to an unscoped claim (mcp:zed) still reaches the scoped thread
# that owns it. Other agents (crux-alpha, zed) only match exactly.
sub claim_message_agent_family {
	my ($a) = @_;
	return '' unless defined $a && !ref $a;
	my $v = "$a";
	$v =~ s/^\s+|\s+$//g;
	return 0 unless length $v;
	return $v =~ m{^([^/]+)/} ? $1 : $v;
}

sub claim_message_agent_match {
	my ($target, $agent) = @_;
	return 0 unless defined $target && !ref $target && defined $agent && !ref $agent;
	my $t = "$target";
	my $a = "$agent";
	return 0 unless length $t && length $a;
	return 1 if $t eq $a;
	my $tb = &claim_message_agent_family($t);
	my $ab = &claim_message_agent_family($a);
	return 0 unless $tb eq $ab;
	# Only the two scoped runtimes have an unscoped legacy form; anything else
	# matches by its exact id (a bare agent name is not a wildcard).
	return 0 unless $tb =~ m{^mcp:} || $tb eq 'coding-agent';
	return 1 if $t !~ m{/} || $a !~ m{/};
	return 0;
}

sub claim_message_matches_agent {
	my ($m, $agent, $opt) = @_;
	return 0 unless ref $m eq 'HASH' && defined $agent && length $agent;
	my $p = &claim_message_priority($m);
	if ($p eq 'emergency') {
		# Feedback 00000010: an emergency note that carries a team or agent
		# address is addressed, not a broadcast: only the agents that address
		# resolves to (to_agents) beside the ordinary `to` match below reach it,
		# so another team's inbox and loiter never see it. A plain to:"all" (or
		# an unaddressed) emergency still fans out to every agent but the sender.
		my $eto = defined $m->{'to'} && !ref $m->{'to'} ? "$m->{'to'}" : '';
		my $addressed = 0;
		for my $t (split /,/, $eto) {
			$t =~ s/^\s+|\s+$//g;
			next unless length $t;
			$addressed = 1 unless lc($t) eq 'all';
		}
		if (!$addressed) {
			return (defined $m->{'from'} && &claim_message_agent_match($m->{'from'}, $agent)) ? 0 : 1;
		}
	}
	return 1 if defined $m->{'to'} && &claim_message_agent_match($m->{'to'}, $agent);
	if (defined $m->{'to'} && !ref $m->{'to'}) {
		for my $t (split /,/, "$m->{'to'}") {
			return 1 if length $t && &claim_message_agent_match($t, $agent);
		}
	}
	for my $a (@{ ref $m->{'to_agents'} eq 'ARRAY' ? $m->{'to_agents'} : [] }) {
		return 1 if defined $a && &claim_message_agent_match($a, $agent);
	}
	# A note addressed by claim id reaches the claim's owner even when the
	# claim was stale or not yet live when the note was sent (to_agents empty).
	my $cdir = ref $opt eq 'HASH' ? ($opt->{'claims_dir'} // '') : '';
	if (defined $cdir && length $cdir && -d $cdir) {
		my @ids;
		push @ids, "$m->{'to'}" if defined $m->{'to'} && !ref $m->{'to'} && "$m->{'to'}" =~ /^\d+$/;
		for my $cid (@{ ref $m->{'to_claims'} eq 'ARRAY' ? $m->{'to_claims'} : [] }) {
			push @ids, "$cid" if defined $cid && !ref $cid && "$cid" =~ /^\d+$/;
		}
		for my $cid (@ids) {
			my $owner = &claim_message_claim_agent($cdir, $cid);
			return 1 if length $owner && &claim_message_agent_match($owner, $agent);
		}
	}
	return 0;
}

# Claim-id -> owner agent, memoized against the claim file's mtime+size:
# recipient matching asks for the owner once per (message, agent) test, and
# neither the claim file nor its owner changes without rewriting that file.
# Process-local like the read cache below; a rewritten claim file changes
# the signature and re-reads. Bounded by a simple clear at the cap.
my %CLAIM_MESSAGE_OWNER_CACHE;
sub claim_message_claim_agent {
	my ($claims_dir, $id) = @_;
	return '' unless defined $claims_dir && length $claims_dir
		&& defined $id && !ref $id && "$id" =~ /^\d+$/;
	my $path = "$claims_dir/$id.json";
	my @st = stat($path);
	return '' unless @st;
	my $sig = "$st[9]:$st[7]";
	my $ent = $CLAIM_MESSAGE_OWNER_CACHE{$path};
	if (defined $ent) {
		my ($s, $o) = split /\t/, $ent, 2;
		return defined $o ? $o : '' if defined $s && $s eq $sig;
	}
	open(my $fh, '<', $path) or return '';
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $c = eval { $JSON->decode($raw // '') };
	my $owner = (ref $c eq 'HASH' && defined $c->{'agent'} && !ref $c->{'agent'}) ? "$c->{'agent'}" : '';
	%CLAIM_MESSAGE_OWNER_CACHE = () if keys %CLAIM_MESSAGE_OWNER_CACHE >= 4096;
	$CLAIM_MESSAGE_OWNER_CACHE{$path} = "$sig\t$owner";
	return $owner;
}

# The thread a message belongs to: the reply chain's root id. A root note's
# thread is its own id; a reply inherits the thread of the note it answers.
sub claim_message_thread_of {
	my ($m) = @_;
	return '' unless ref $m eq 'HASH';
	return "$m->{'thread'}" if defined $m->{'thread'} && length $m->{'thread'} && !ref $m->{'thread'};
	return "$m->{'id'}" if defined $m->{'id'} && length $m->{'id'} && !ref $m->{'id'};
	return '';
}

# Every recipient of a note except the replying agent, for --reply-all: the
# sender, the resolved to_agents and (when it names someone) the `to` field.
# Claim ids and the literal 'all' are not agent addresses and are dropped.
sub claim_message_reply_recipients {
	my ($parent, $self) = @_;
	return [] unless ref $parent eq 'HASH';
	my @out;
	my %seen;
	my $self_id = defined $self && !ref $self ? "$self" : '';
	my $push = sub {
		my ($a) = @_;
		return unless defined $a && !ref $a;
		my $v = "$a";
		$v =~ s/^\s+|\s+$//g;
		return unless length $v;
		return if $v eq 'all' || $v eq 'leader' || $v =~ /^\d+$/ || $v =~ m{^team:};
		return if length $self_id && &claim_message_agent_match($v, $self_id);
		return if $seen{$v}++;
		push @out, $v;
	};
	$push->($parent->{'from'});
	$push->($parent->{'to'});
	for my $a (@{ ref $parent->{'to_agents'} eq 'ARRAY' ? $parent->{'to_agents'} : [] }) { $push->($a); }
	return \@out;
}

# Real time push of an agent message to the house's live pages: the open
# Claims pane and any listener sees a new note at once, not only on the next
# board poll. Best effort and silent: when no websocket worker is listening
# (a test checkout, a bare script host) it returns 0 and the message stays on
# disk for the normal inbox/piggyback delivery. In a booted house process with
# Websocket::send already loaded that function is used; a standalone CLI
# writes the same length-prefixed Sereal envelope to the ws socket.
sub claim_message_push {
	my ($common, $root, $payload) = @_;
	return 0 unless ref $payload eq 'HASH';
	my %frame = %$payload;
	my $forced = (defined $ENV{'JAWNOS_WS_SOCKET'} && length $ENV{'JAWNOS_WS_SOCKET'}) ? $ENV{'JAWNOS_WS_SOCKET'} : '';
	if (!length $forced && defined &Websocket::send) {
		my $ok = eval { &Websocket::send('server', \%frame) ? 1 : 0 };
		return $ok ? 1 : 0;
	}
	my @cands;
	push @cands, $forced if length $forced;
	push @cands, "$root/run/ws/ws" if defined $root && length $root;
	my $home = $ENV{'HOME'};
	if (defined $home && length $home) {
		push @cands, "$home/jawnos/run/ws/ws", "$home/.president/ws";
	}
	my $sock_path = '';
	for my $p (@cands) { if (-S $p) { $sock_path = $p; last; } }
	return 0 unless length $sock_path;
	my $json = eval { $JSON->encode(\%frame) };
	return 0 unless defined $json && length $json;
	my $ok = eval {
		require Sereal::Encoder;
		require IO::Socket::UNIX;
		require Socket;
		require Sereal::Decoder;
		my $enc = Sereal::Encoder->new({ compress => Sereal::Encoder::SRL_ZSTD(), compress_level => 3 });
		my $sock = IO::Socket::UNIX->new(Type => Socket::SOCK_STREAM(), Peer => $sock_path) or die 'connect';
		my $wsm = {
			app => 'server', environment => 'manager', message => $json,
			uuid => sprintf('%010d%05d', time(), $$ % 100000),
			server_time => time() * 1000, timestamp => time() * 1000,
		};
		my $blob = $enc->encode($wsm);
		my $packet = pack('N', length($blob)) . $blob;
		my $off = 0;
		while ($off < length $packet) {
			my $w = syswrite($sock, $packet, length($packet) - $off, $off);
			die 'write' unless defined $w && $w > 0;
			$off += $w;
		}
		close $sock;
		1;
	};
	return $ok ? 1 : 0;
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

# The warranty a new claim-board message carries, in seconds from its write
# time. The default is 14 days; 0 (or negative) means no warranty, so the
# message lives until the daily age or dead-recipient rule removes it.
my $CLAIM_MESSAGE_WARRANTY_SECONDS = 14 * 86400;

sub claim_message_warranty_seconds {
	my ($given) = @_;
	return int($given) if defined $given && !ref $given && "$given" =~ /^-?\d+$/;
	my $env = $ENV{'JAWNOS_CLAIM_MESSAGE_WARRANTY'};
	return int($env) if defined $env && $env =~ /^-?\d+$/;
	return $CLAIM_MESSAGE_WARRANTY_SECONDS;
}

sub claim_message_warranty_at {
	my ($time, $seconds) = @_;
	$time = int($time // 0);
	$seconds = &claim_message_warranty_seconds($seconds);
	return 0 if $seconds <= 0;
	return $time + $seconds;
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
	my ($msgs, $opt) = @_;
	return '' unless ref $msgs eq 'ARRAY' && @$msgs;
	my ($selected, $hidden) = &claim_message_select($msgs, $opt);
	$msgs = $selected;
	return '' unless @$msgs;
	my ($em, $hi, $normal) = (0, 0, 0);
	for my $m (@$msgs) {
		my $p = &claim_message_priority($m);
		$em++ if $p eq 'emergency';
		$hi++ if $p eq 'high';
		$normal++ if $p eq 'normal';
	}
	my $header;
	if (!$normal && $em && !$hi) {
		$header = @$msgs > 1 ? scalar(@$msgs) . ' unread emergency broadcasts:' : 'EMERGENCY broadcast:';
	}
	elsif (!$normal && $em) {
		$header = scalar(@$msgs) > 1
			? scalar(@$msgs) . ' unread high-priority/emergency messages:'
			: 'unread high-priority/emergency message:';
	}
	elsif (!$normal) {
		$header = @$msgs > 1 ? scalar(@$msgs) . ' unread high-priority messages:' : 'unread high-priority message:';
	}
	else {
		$header = @$msgs > 1 ? scalar(@$msgs) . ' unread claim messages:' : 'unread claim message:';
	}
	my @lines = ('', "[claim board] $header");
	for my $m (@$msgs) {
		my $prio = &claim_message_priority($m);
		my $id = defined $m->{'id'} ? $m->{'id'} : '?';
		my $from = defined $m->{'from'} ? $m->{'from'} : '?';
		my $age = &claim_message_age_text(time() - ($m->{'time'} // time()));
		my $text = defined $m->{'text'} ? "$m->{'text'}" : '';
		my $tags = '';
		$tags .= ' [emergency]' if $prio eq 'emergency';
		my $st = &claim_message_reply_status($m->{'status'});
		$tags .= " [$st]" if length $st;
		my $rt = defined $m->{'reply_to'} && length $m->{'reply_to'} ? " (reply to #$m->{'reply_to'})" : '';
		push @lines, "  #$id$tags$rt from $from ($age ago): $text";
	}
	push @lines, "  (+$hidden older unread note" . ($hidden == 1 ? '' : 's')
		. '; jawnos_claims action inbox shows all)' if $hidden > 0;
	push @lines, '  Reply: jawnos_claim message --to <agent> --reply-to <id> [--reply-all] [--status ack|affirm|dismiss] --text "..." (Coding: perl scripts/agent_claim.pl message); all: jawnos_claims action inbox';
	return "\n" . join("\n", @lines);
}

# Repair mojibake in one string: text that was UTF-8 bytes read as
# Latin-1/cp1252 characters and encoded again (an em dash stored as three
# Latin-1 chars). Fires only when the whole string round-trips cp1252 ->
# strict UTF-8 to something different; correct text is unchanged. Encode
# consumes its source, so pass copies. Notifications read through here
# must show the repaired text even before the stored file is rewritten
# (scripts/agent_claim.pl repair-encoding rewrites the files).
sub claim_message_fix_mojibake {
	my ($s) = @_;
	return $s unless defined $s && !ref $s;
	for (1 .. 3) {
		last unless $s =~ /[^\x00-\x7F]/;
		my $src = $s;
		my $bytes = eval { Encode::encode('cp1252', $src, Encode::FB_CROAK) };
		if (!defined $bytes) { my $src2 = $s; $bytes = eval { Encode::encode('iso-8859-1', $src2, Encode::FB_CROAK) }; }
		last unless defined $bytes;
		my $raw = $bytes;
		my $fixed = eval { Encode::decode('UTF-8', $raw, Encode::FB_CROAK) };
		last unless defined $fixed && $fixed ne $s;
		$s = $fixed;
	}
	return $s;
}

sub claim_message_fix_deep {
	my ($v) = @_;
	if (ref $v eq 'HASH') {
		for my $k (keys %{$v}) {
			if (ref $v->{$k}) { claim_message_fix_deep($v->{$k}); }
			elsif (defined $v->{$k}) { $v->{$k} = claim_message_fix_mojibake("$v->{$k}"); }
		}
	}
	elsif (ref $v eq 'ARRAY') {
		for my $e (@{$v}) {
			if (ref $e) { claim_message_fix_deep($e); }
			elsif (defined $e) { $e = claim_message_fix_mojibake("$e"); }
		}
	}
	return $v;
}

# Stat-keyed decode cache for repeated board scans (the Coding wake tick
# every 5s, the team-wait mailbox scan every 1s): a message file is opened
# and JSON-decoded once per (mtime,size) signature per process instead of
# once per scan. Returns the cached hash itself — callers must not mutate
# it (copy first if they need to annotate). Undecodable or vanished files
# cache as undef under their signature like any other entry.
my %CLAIM_MESSAGE_READ_CACHE;
sub claim_message_read_cached {
	my ($path) = @_;
	return undef unless defined $path && !ref $path && length $path;
	my @st = stat($path);
	return undef unless @st;
	my $sig = "$st[9]:$st[7]";
	my $ent = $CLAIM_MESSAGE_READ_CACHE{$path};
	return $ent->[1] if $ent && $ent->[0] eq $sig;
	my $m;
	if (open(my $fh, '<', $path)) {
		local $/;
		my $raw = <$fh>;
		close $fh;
		$m = eval { $JSON->decode($raw // '') };
		claim_message_fix_deep($m) if ref $m eq 'HASH';
	}
	$m = undef unless ref $m eq 'HASH';
	%CLAIM_MESSAGE_READ_CACHE = () if keys %CLAIM_MESSAGE_READ_CACHE >= 4096;
	$CLAIM_MESSAGE_READ_CACHE{$path} = [$sig, $m];
	return $m;
}

# Read the messages dir and return the unread notes for this agent that are not
# in the delivered hash. $opts->{'cache'} (a hash ref)
# keeps parsed entries across calls, so a message file is opened once per run
# or server process. Every note caches the DECODED hash (a legacy 'H:<json>' string entry is
# decoded once and upgraded in place), so a repeated call in a long-lived
# process does recipient matching only, never a JSON decode per note —
# the same rule the MCP server applies to its wait-loop poll.
sub claim_message_unread {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $dir = defined $opts->{'messages_dir'} ? "$opts->{'messages_dir'}" : '';
	my $agent = defined $opts->{'agent'} ? "$opts->{'agent'}" : '';
	return [] unless length $dir && length $agent && -d $dir;
	my $cache = ref $opts->{'cache'} eq 'HASH' ? $opts->{'cache'} : {};
	my $delivered = ref $opts->{'delivered'} eq 'HASH' ? $opts->{'delivered'} : {};
	my $cdir = defined $opts->{'claims_dir'} ? "$opts->{'claims_dir'}" : '';
	my $mopt = length $cdir ? { claims_dir => $cdir } : undef;
	opendir(my $dh, $dir) or return [];
	my @ids = sort { $a <=> $b } map { /^(\d+)\.json$/ ? $1 : () } readdir($dh);
	closedir $dh;
	@ids = @ids[ -300 .. $#ids ] if @ids > 300;
	my @out;
	for my $id (@ids) {
		my $entry = $cache->{$id};
		my $m;
		if (ref $entry eq 'HASH') {
			$m = $entry;
		}
		elsif (!defined $entry) {
			open(my $fh, '<', "$dir/$id.json") or next;
			local $/;
			my $raw = <$fh>;
			close $fh;
			$raw = '' unless defined $raw;
			my $dm = eval { $JSON->decode($raw) };
			claim_message_fix_deep($dm) if ref $dm eq 'HASH';
			if (ref $dm eq 'HASH' && &claim_message_is_piggyback($dm)) {
				$cache->{$id} = $dm;
				$m = $dm;
			}
			else {
				$cache->{$id} = 'N';
			}
		}
		elsif (length $entry > 2 && substr($entry, 0, 2) eq 'H:') {
			$m = eval { $JSON->decode(substr($entry, 2)) };
			claim_message_fix_deep($m) if ref $m eq 'HASH';
			$cache->{$id} = $m if ref $m eq 'HASH';
		}
		next unless ref $m eq 'HASH';
		my $copy = { %$m };   # never hand out (or annotate) the cached hash
		$copy->{'id'} = $id unless defined $copy->{'id'} && length $copy->{'id'};
		next unless &claim_message_matches_agent($copy, $agent, $mopt);
		next if $delivered->{$id};
		push @out, $copy;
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

# ---- the person (Me → My name) as a message recipient ----------------------
# An agent can message the person: `to` names `me`, `owner`, `you` or the
# spelling in the Me configure My name setting. The name lookup reads the
# setting when the house is booted (setting_grabber) and otherwise reads the
# house DB beside the shared git dir, so the standalone claim and team CLIs
# resolve the same name. Fixed tokens always work even when no name is set.
sub claim_message_person_name {
	my ($common, $given) = @_;
	return "$given" if defined $given && !ref $given && length "$given";
	if (defined &setting_grabber) {
		my $n = eval { &setting_grabber({ app => 'me', setting => 'my_name' }) };
		return "$n" if defined $n && !ref $n && length "$n";
	}
	my $db = (defined $ENV{'JAWNOS_PERSON_DB'} && length $ENV{'JAWNOS_PERSON_DB'}) ? $ENV{'JAWNOS_PERSON_DB'} : '';
	if (!length $db && defined $common && length $common) {
		my $root = "$common";
		$root =~ s{/[^/]+/?$}{};
		$db = "$root/database/jawnos.db";
	}
	return '' unless length $db && -f $db;
	my $name = '';
	eval {
		require DBI;
		my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 0, PrintError => 0, ReadOnly => 1 });
		return unless $dbh;
		my $row = $dbh->selectrow_arrayref("select value from settings where app = 'me' and setting = 'my_name' order by server_time desc limit 1");
		$name = (ref $row eq 'ARRAY' && defined $row->[0]) ? "$row->[0]" : '';
		$dbh->disconnect;
	};
	$name =~ s/^\s+|\s+$//g;
	return $name;
}

sub claim_message_person_tokens {
	my ($name) = @_;
	my %tok = map { $_ => 1 } qw(me owner you);
	if (defined $name && !ref $name) {
		my $n = lc "$name";
		$n =~ s/^\s+|\s+$//g;
		$tok{$n} = 1 if length $n;
	}
	return \%tok;
}

sub claim_message_person_target {
	my ($to, $name) = @_;
	return 0 unless defined $to && !ref $to;
	my $tok = &claim_message_person_tokens($name);
	my $whole = lc "$to";
	$whole =~ s/^\s+|\s+$//g;
	return 1 if length $whole && $tok->{$whole};
	for my $t (split /,/, lc "$to") {
		$t =~ s/^\s+|\s+$//g;
		next unless length $t;
		return 1 if $tok->{$t};
	}
	return 0;
}

sub claim_message_is_person {
	my ($m, $name) = @_;
	return 0 unless ref $m eq 'HASH';
	return 1 if $m->{'person'};
	return 1 if &claim_message_person_target($m->{'to'}, $name);
	if (ref $m->{'to_agents'} eq 'ARRAY') {
		for my $a (@{ $m->{'to_agents'} }) {
			return 1 if &claim_message_person_target($a, $name);
		}
	}
	return 0;
}

sub claim_message_from_person {
	my ($m, $name) = @_;
	return 0 unless ref $m eq 'HASH';
	my $from = $m->{'from'};
	return 0 unless defined $from && !ref $from && length "$from";
	my $tok = &claim_message_person_tokens($name);
	my $f = lc "$from";
	$f =~ s/^\s+|\s+$//g;
	return 1 if $tok->{$f};
	return &claim_message_person_target($from, $name);
}
