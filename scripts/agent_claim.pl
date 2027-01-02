#!/usr/bin/perl
# agent_claim.pl - the shared claim board: who is working on what, before they edit.
#
#   perl scripts/agent_claim.pl claim --goal "camera shutter" \
#        --paths public/js/manager/camera.js,lib/JawnOS/Controller/manager_camera.pm
#   perl scripts/agent_claim.pl claim --goal "..." --next "wire the route"
#   perl scripts/agent_claim.pl list
#   perl scripts/agent_claim.pl list --json
#   perl scripts/agent_claim.pl check --paths public/js/manager/camera.js
#   perl scripts/agent_claim.pl warn --paths public/js/manager/camera.js
#   perl scripts/agent_claim.pl claim --goal "..." --paths lib/Coop.pm --shared
#   perl scripts/agent_claim.pl message --to 00000001 --text "changing Coop.pm"
#   perl scripts/agent_claim.pl message --to 00000001 --text "stop" --priority high
#   perl scripts/agent_claim.pl message --to me --text "the build is green" --priority high
#   perl scripts/agent_claim.pl message --to 00000001 --reply-to 00000009 --text "ok" --status affirm
#   perl scripts/agent_claim.pl reply --id 00000009 --text "on it" --status ack
#   perl scripts/agent_claim.pl reply --id 00000009 --text "same here" --all
#   perl scripts/agent_claim.pl inbox [--all] [--json]
#   perl scripts/agent_claim.pl release
#   perl scripts/agent_claim.pl release --id 7
#   perl scripts/agent_claim.pl release --worktree /path/to/.worktrees/task
#   perl scripts/agent_claim.pl prune
#   perl scripts/agent_claim.pl repair-encoding
#   perl scripts/agent_claim.pl pulse [--id N | --worktree PATH | --agent ID]
#                                    [--phase working|landing|blocked|review]
#                                    [--tool NAME] [--lease SECONDS]
#
# Claims live in <git-common-dir>/agent-claims/: untracked, never committed,
# and shared by the primary checkout and every linked worktree on this box (the
# same place the land queue keeps its tickets). One JSON file per claim; ids
# come from a lock-serialised counter. A claim names a goal, the paths the agent
# means to edit and the worktree it is working in, so the next agent can see the
# overlap before it writes - the land queue only knows work after it is
# committed, and .shots/AGENT-CHECKPOINT.md stays inside one worktree.
#
# A claim is live within the hard TTL (JAWNOS_CLAIM_TTL, default 12h), while
# its worktree still exists, and - once it has a pulse - while its pulse is
# inside its one-hour lease (3600s in every phase; see
# Domain/ClaimPulse.pm). Every tool call an agent makes refreshes `pulse`;
# a crashed agent stops pulsing and the claim goes stale at the lease, not the
# 12h TTL. `claim` sets phase working and pulses; `pulse --phase landing` is
# the slow lease a queued landing uses. Re-running
# claim from the same worktree refreshes that worktree's claim and updates the
# fields passed. A claim is refused when its paths overlap a live claim of
# another agent on a path that is not one of the hot files named in
# docs/AGENTS-concurrency.md ("Hot files") or a test file (t/); an overlap on
# only hot or test paths is reported as hot and allowed. Per-file --areas
# (below) can turn a same-file overlap between disjoint declared areas into
# an allowed area share. Doc and prose paths
# (docs/, *.md, AGENTS.md, .agents/, LICENSE) are reported as doc and allowed
# too: the docs gate makes many agents edit the same tracked doc in the same
# commit. A claim may mark
# its paths shared (--shared):
# when both claims opted in, an overlap is reported as a shared co-edit and
# allowed; one-sided --shared does not admit an overlap. A claim may also mark
# its paths exclusive (--exclusive): an overlap with it is refused even where
# hot or doc paths would be allowed, and even when both sides pass --shared.
# --areas path#symbol / path#start-end narrows one file's claim to a symbol or a
# 1-based line range: when BOTH claims declare areas for the exact same file and
# every pair is provably disjoint (different symbols, or non-overlapping ranges;
# symbol-vs-range and glob paths never prove), the overlap is an allowed 'area'
# share instead of a refusal - exclusive included, since the exclusivity reads
# on the declared area. Any missing area falls back to the whole-file rule
# above; legacy claims without areas are unchanged. A refresh without --areas
# keeps them; --areas '' clears them.
# --force claims over a
# conflict and records the claim ids it overrode. Agents can leave each other a
# message with `message --to <claim-id|task|agent> --text TEXT` and read their
# inbox with `inbox` (newest first, at most 10 by default; `--limit N` or
# `--all` shows more); messages live beside claims in messages/. A
# message with --priority high is delivered once to its recipient (MCP or
# Coding agent) and one with --priority emergency is broadcast to every agent
# on its next tool result; --to may be omitted for an emergency. A message may
# answer another (--reply-to ID, optional --reply-all) and carry a reply status
# (--status ack|affirm|dismiss). `reply --id ID --text TEXT` answers a note: it
# goes to the parent's sender unless --to names another target, and --all
# addresses every participant of the parent note except the sender. Every
# written message is pushed to the house's live pages over the websocket worker
# (best effort: agent_message + agent_claims changed) so an open Claims pane
# refreshes at once. `--to me` (or owner, you, or the Me → My name setting)
# messages the person: the note is marked person => 1 and the Teams board's
# Message modal shows it in the personal chat log, with a notification.
# release --worktree PATH is the system path the lander and worktree_gc use
# after removing a worktree (no owner check); any other release removes only
# the caller's own claim unless --force.
#
# Exit: 0 ok / claimed / no conflicting claim - 1 refused or a conflict was
# found by check - 2 usage or not inside a git worktree.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use Digest::SHA qw(sha1_hex);
use Encode qw(decode encode FB_CROAK);
use Fcntl qw(:flock);
use File::Basename qw(basename dirname);
use File::Path qw(make_path);
use Getopt::Long qw(GetOptions);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Storable qw(nstore retrieve);
use Symbol qw(gensym);
use Sys::Hostname qw(hostname);

my $DIR_NAME    = 'agent-claims';
my $LOCK_NAME   = '.lock';
my $DEFAULT_TTL = 12 * 3600;
my $CACHE_DIR     = '.cache';
my $CACHE_EXT     = '.sto';
# The cache stores records after this script's normalization, so it is keyed to
# the script's own source: any edit to this file or a normalizer it calls
# invalidates every cache with no constant to remember to bump.
my $CACHE_VERSION_CACHE;
sub cache_version {
	return $CACHE_VERSION_CACHE if defined $CACHE_VERSION_CACHE;
	my $sha = eval {
		open(my $fh, '<', __FILE__) or die;
		binmode $fh;
		local $/;
		my $src = <$fh>;
		close $fh;
		sha1_hex(defined $src ? $src : '');
	};
	$CACHE_VERSION_CACHE = defined $sha && length $sha ? $sha : 'v1';
	return $CACHE_VERSION_CACHE;
}

# The pulse lease defaults live beside the claim board (Domain/ClaimPulse.pm) so
# the script, the domain reader and the landing scripts agree. The script keeps
# its own copy of the six-line rules so it stays standalone (no house boot) and
# t/2119-claim-pulse.t pins the two in step.
sub pulse_phase_ok {
	my ($p) = @_;
	return $p =~ /^(?:working|landing|blocked|review)$/ ? 1 : 0;
}
sub pulse_lease_default {
	my ($p) = @_;
	$p = defined $p && pulse_phase_ok($p) ? $p : 'working';
	return 3600;
}

# An agent id may carry its thread scope after a slash (mcp:zed/<scope>,
# coding-agent/<scope>); a claim written without the scope carries only the
# base label. The bare label and a scoped id from the same base are one owner,
# so a scoped claim or pulse refreshes that claim and upgrades its agent id.
sub claim_agent_base {
	my ($a) = @_;
	return '' unless defined $a && length $a;
	return $1 if $a =~ m{^(.+?)/[A-Za-z0-9._:-]{4,120}$};
	return $a;
}
sub same_claim_owner {
	my ($stored, $caller) = @_;
	$stored = defined $stored ? "$stored" : '';
	$caller = defined $caller ? "$caller" : '';
	return 1 if $stored eq $caller;
	my ($sb, $cb) = (claim_agent_base($stored), claim_agent_base($caller));
	return 1 if length $sb && $sb eq $cb && ($stored eq $sb || $caller eq $cb);
	return 0;
}

# Release is stricter than claim/pulse: only the exact id, or a scoped caller
# releasing a bare-label claim of its client, owns a claim for removal. A
# scope-less caller cannot say which thread a scoped claim belongs to.
sub release_owner_ok {
	my ($stored, $caller) = @_;
	$stored = defined $stored ? "$stored" : '';
	$caller = defined $caller ? "$caller" : '';
	return 0 unless length $stored && length $caller;
	return 1 if $stored eq $caller;
	my $cb = claim_agent_base($caller);
	return 1 if $cb ne $caller && $stored eq $cb;
	return 0;
}

my $JSON     = JSON::PP->new->utf8->canonical->pretty;
my $JSON_ONE = JSON::PP->new->utf8->canonical;

# Claim goals, notes and messages are arbitrary text (em dashes, CJK, emoji).
# Give both output streams a UTF-8 layer so a character string is encoded on
# the way out instead of warning "Wide character in print". JSON written to
# files stays $JSON/$JSON_ONE (UTF-8 bytes); JSON printed to stdout uses
# $JSON_OUT, which returns characters for the layer to encode.
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');
my $JSON_OUT = JSON::PP->new->canonical;

# The message rules (reply status, reply-all recipients, thread, agent-family
# match, realtime push) live in Domain/ClaimMessages.pm, shared with the MCP
# server and the Coding agent. The script loads the module on demand so it stays
# a standalone CLI with no house boot; a fixture repo without the file gets the
# script's own minimal fallbacks and still runs.
my $CLAIM_MESSAGES_LOADED = 0;
sub claim_messages_ready {
	return 1 if $CLAIM_MESSAGES_LOADED;
	my $root = abs_path(dirname(abs_path($0)) . '/..');
	for my $cand ("$root/lib/JawnOS/Domain/ClaimMessages.pm",
		(defined $ENV{'JAWNOS_CLAIM_MESSAGES'} ? $ENV{'JAWNOS_CLAIM_MESSAGES'} : ())) {
		next unless -f $cand;
		my $ok = eval { require $cand; 1 };
		$CLAIM_MESSAGES_LOADED = 1 if $ok;
		last;
	}
	return $CLAIM_MESSAGES_LOADED;
}

# Agent names (Domain/AgentNames.pm) resolve a human name in --to to its agent
# id, so an agent can message another by name. Loaded on demand like
# ClaimMessages; a fixture repo without the module keeps the bare target.
my $AGENT_NAMES_LOADED = 0;
sub agent_names_ready {
	return 1 if $AGENT_NAMES_LOADED;
	my $root = abs_path(dirname(abs_path($0)) . '/..');
	for my $cand ("$root/lib/JawnOS/Domain/AgentNames.pm",
		(defined $ENV{'JAWNOS_AGENT_NAME_MODULE'} ? $ENV{'JAWNOS_AGENT_NAME_MODULE'} : ())) {
		next unless -f $cand;
		my $ok = eval { require $cand; 1 };
		$AGENT_NAMES_LOADED = 1 if $ok;
		last;
	}
	return $AGENT_NAMES_LOADED;
}

# The human-readable name for each agent id in the registry, loaded once for
# a board listing so a claim row can show the name instead of the raw
# mcp:<client>/<scope> id. A checkout without the names module (or without a
# registry) keeps the bare ids.
sub agent_name_map {
	my ($common) = @_;
	my %by_agent;
	if (agent_names_ready()) {
		my $all = eval { subs::agent_name_load($common) };
		if (ref $all eq 'HASH') {
			for my $rec (values %$all) {
				next unless ref $rec eq 'HASH';
				my $a = $rec->{'agent'};
				my $n = $rec->{'name'};
				next unless defined $a && !ref $a && length "$a" && defined $n && !ref $n && length "$n";
				$by_agent{"$a"} = "$n";
			}
		}
	}
	return \%by_agent;
}

# How a claim names its agent on the board: the human-readable name when the
# agent has taken one, otherwise the bare agent id.
sub claim_agent_label {
	my ($c) = @_;
	return '?' unless ref $c eq 'HASH';
	my $n = $c->{'name'};
	return "$n" if defined $n && !ref $n && length "$n";
	my $a = $c->{'agent'};
	return (defined $a && !ref $a && length "$a") ? "$a" : '?';
}

# Fallbacks used only when Domain/ClaimMessages.pm is not beside the script (a
# bare fixture copy): the same three rules, kept tiny on purpose.
sub _msg_agent_match {
	my ($target, $agent) = @_;
	return 0 unless defined $target && defined $agent && length $target && length $agent;
	return 1 if $target eq $agent;
	my ($tb) = $target =~ m{^([^/]+)/};
	my ($ab) = $agent =~ m{^([^/]+)/};
	$tb //= $target;
	$ab //= $agent;
	return 0 unless $tb eq $ab;
	return 0 unless $tb =~ m{^mcp:} || $tb eq 'coding-agent';
	return 1 if $target !~ m{/} || $agent !~ m{/};
	return 0;
}
sub _msg_status {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	my $s = lc "$v";
	$s =~ s/^\s+|\s+$//g;
	return 'ack' if $s eq 'ack' || $s eq 'acknowledge' || $s eq 'acknowledged';
	return 'affirm' if $s eq 'affirm' || $s eq 'affirmed' || $s eq 'accept' || $s eq 'accepted' || $s eq 'approve' || $s eq 'approved' || $s eq 'yes';
	return 'dismiss' if $s eq 'dismiss' || $s eq 'dismissed' || $s eq 'decline' || $s eq 'declined' || $s eq 'reject' || $s eq 'rejected' || $s eq 'no';
	return '';
}
sub _msg_thread_of {
	my ($m) = @_;
	return '' unless ref $m eq 'HASH';
	return "$m->{'thread'}" if defined $m->{'thread'} && length $m->{'thread'};
	return "$m->{'id'}" if defined $m->{'id'} && length $m->{'id'};
	return '';
}
sub _msg_reply_recipients {
	my ($parent, $self) = @_;
	return [] unless ref $parent eq 'HASH';
	my (@out, %seen);
	my $push = sub {
		my ($a) = @_;
		return unless defined $a && !ref $a && length "$a";
		return if $a eq 'all' || $a eq 'leader' || $a =~ /^\d+$/ || $a =~ m{^team:};
		return if defined $self && length $self && $a eq $self;
		return if $seen{$a}++;
		push @out, $a;
	};
	$push->($parent->{'from'});
	$push->($parent->{'to'});
	$push->($_) for @{ ref $parent->{'to_agents'} eq 'ARRAY' ? $parent->{'to_agents'} : [] };
	return \@out;
}

# The paths docs/AGENTS-concurrency.md calls hot: nearly every task touches
# them, so sharing one is expected and reported, not refused.
my @HOT_EXACT = (
	'lib/JawnOS/Manager/Index.pm',
	'lib/JawnOS/Manager/Declarations.pm',
	'lib/JawnOS/Domain/Loader.pm',
	'perl/language.pl',
);
my @HOT_PREFIX = (
	'lib/JawnOS/Routes/',
	'perl/help/topics_',
);
# Every test path (t/) is shared like a hot file: agents changing code update
# tests beside it and a test-file rebase is cheap, so a test-file claim must
# not stop another agent. The Manager map pins (t/54, t/58, t/91, t/11, t/99)
# are included.
my @HOT_TEST = (
	qr{^t(?:/|$)},
);

# Doc/prose paths are shared like hot files: the docs gate makes many agents
# edit the same tracked doc in one commit, and prose rebases cheaply, so an
# overlap on only prose is reported ("shares doc path"), never refused.
# Mirrors prose_rel in scripts/agent_write.pl.
my @PROSE_PREFIX = ('docs/', '.agents/', '.shots/');
my @PROSE_EXACT  = ('docs', '.agents', '.shots', 'LICENSE');

my $cmd = 'list';
if (@ARGV && $ARGV[0] !~ /^-/) {
	$cmd = shift @ARGV;
}

my %opt = (
	'agent' => undef,
	'goal'  => undef,
	'paths' => undef,
	'areas' => undef,
	'task'  => undef,
	'note'  => undef,
	'next'  => undef,
	'id'    => undef,
	'worktree' => undef,
	'ttl'   => undef,
	'force' => 0,
	'shared' => undef,
	'exclusive' => undef,
	'to'    => undef,
	'text'  => undef,
	'priority' => undef,
	'reply-to' => undef,
	'reply-all' => 0,
	'status' => undef,
	'job'   => undef,
	'no_job' => 0,
	'phase' => undef,
	'tool'  => undef,
	'lease' => undef,
	'ticket' => undef,
	'warranty' => undef,
	'no_warranty' => 0,
	'all'   => 0,
	'topic' => undef,
	'within' => undef,
	'verbose' => 0,
	'limit' => undef,
	'json'  => 0,
	'help'  => 0,
);
GetOptions(
	'agent=s'       => \$opt{'agent'},
	'goal=s'        => \$opt{'goal'},
	'paths|path=s@' => \$opt{'paths'},
		'areas=s@'      => \$opt{'areas'},
	'task=s'        => \$opt{'task'},
	'topic=s'       => \$opt{'topic'},
	'within=s'      => \$opt{'within'},
	'verbose|full'  => \$opt{'verbose'},
	'limit=s'       => \$opt{'limit'},
	'note=s'        => \$opt{'note'},
	'next=s'        => \$opt{'next'},
	'id=s'          => \$opt{'id'},
	'worktree=s'    => \$opt{'worktree'},
	'ttl=s'         => \$opt{'ttl'},
	'force'         => \$opt{'force'},
	'shared!'       => \$opt{'shared'},
	'exclusive!'    => \$opt{'exclusive'},
	'job=s'         => \$opt{'job'},
	'thread=s'      => \$opt{'thread'},
	'no-job'        => \$opt{'no_job'},
	'to=s'          => \$opt{'to'},
	'text=s'        => \$opt{'text'},
	'priority=s'    => \$opt{'priority'},
	'reply-to=s'    => \$opt{'reply-to'},
	'reply-all'     => \$opt{'reply-all'},
	'status=s'      => \$opt{'status'},
	'phase=s'       => \$opt{'phase'},
	'tool=s'        => \$opt{'tool'},
	'lease=s'       => \$opt{'lease'},
	'ticket=s'      => \$opt{'ticket'},
	'warranty=s'    => \$opt{'warranty'},
	'no-warranty'   => \$opt{'no_warranty'},
	'all'           => \$opt{'all'},
	'json'          => \$opt{'json'},
	'help|h'        => \$opt{'help'},
) or usage(2);

usage(0) if $opt{'help'};

# Command-line text arrives as UTF-8 bytes; decode it to Perl characters
# before the utf8 JSON encoder sees it or stored text double-encodes
# (an em dash shows as three Latin-1 characters). See agent_jobs.pl.
for my $k (keys %opt) {
	my $v = $opt{$k};
	if (ref $v eq 'ARRAY') { $opt{$k} = [ map { claim_board_text($_) } @$v ]; }
	elsif (defined $v && !ref $v) { $opt{$k} = claim_board_text($v); }
}

my ($root, $common) = repo();
if    ($cmd eq 'claim')   { cmd_claim($root, $common) }
elsif ($cmd eq 'list')    { cmd_list($root, $common) }
elsif ($cmd eq 'check')   { cmd_check($root, $common) }
elsif ($cmd eq 'release') { cmd_release($root, $common) }
elsif ($cmd eq 'adopt')   { cmd_adopt($root, $common) }
elsif ($cmd eq 'prune')   { cmd_prune($root, $common) }
elsif ($cmd eq 'warn')    { cmd_warn($root, $common) }
elsif ($cmd eq 'message') { cmd_message($root, $common) }
elsif ($cmd eq 'reply')   { cmd_reply($root, $common) }
elsif ($cmd eq 'inbox')   { cmd_inbox($root, $common) }
elsif ($cmd eq 'show')    { cmd_show($root, $common) }
elsif ($cmd eq 'pulse')   { cmd_pulse($root, $common) }
elsif ($cmd eq 'write-guard') { cmd_write_guard($root, $common) }
elsif ($cmd eq 'repair-encoding') { cmd_repair_encoding($root, $common) }
else { fail(2, "unknown command '$cmd' (want claim, list, check, warn, release, prune, message, reply, inbox, show, pulse, write-guard or repair-encoding)") }

sub usage {
	my ($code) = @_;
	my $fh = $code ? \*STDERR : \*STDOUT;
	print {$fh} <<'USAGE';
agent_claim.pl - the shared claim board for agents working this repo at once

  perl scripts/agent_claim.pl claim --goal "TEXT" [--paths a,b,c] [--task slug]
                                    [--areas path#symbol,path#start-end] [--next TEXT] [--note TEXT] [--agent ID]
                                    [--job JOB_ID] [--no-job]
                                    [--id N] [--shared | --no-shared]
                                    [--exclusive | --no-exclusive]
                                    [--force] [--ttl SECONDS]
  perl scripts/agent_claim.pl list [--topic TEXT] [--paths a,b] [--task SLUG]
                                    [--within DURATION] [--verbose] [--limit N]
                                    [--json] [--ttl SECONDS]
  perl scripts/agent_claim.pl check --paths a,b,c | --task slug
                                    [--shared] [--areas path#symbol,...] [--json]
  perl scripts/agent_claim.pl warn --paths a,b,c [--areas path#symbol,...] [--worktree PATH]
                                    [--ttl SECONDS] [--json]
  perl scripts/agent_claim.pl release [--id N | --task slug | --worktree PATH]
                                    [--agent ID] [--force]
  perl scripts/agent_claim.pl prune [--json] [--ttl SECONDS]
  perl scripts/agent_claim.pl repair-encoding [--json]
  perl scripts/agent_claim.pl message --to TARGET --text TEXT
                                    [--priority normal|high|emergency] [--agent ID]
                                    [--reply-to ID] [--reply-all]
                                    [--status ack|affirm|dismiss]
                                    [--warranty SECONDS | --no-warranty]
                                    (--to may be omitted when priority emergency; TARGET may be `me` to message the person)
  perl scripts/agent_claim.pl reply --id ID --text TEXT [--all]
                                    [--status ack|affirm|dismiss]
                                    [--priority normal|high|emergency] [--to TARGET]
                                    [--warranty SECONDS | --no-warranty]
  perl scripts/agent_claim.pl inbox [--all] [--limit N] [--agent ID] [--json]
  perl scripts/agent_claim.pl show --id ID [--json]
  perl scripts/agent_claim.pl pulse [--id N | --worktree PATH | --agent ID]
                                    [--phase working|landing|blocked|review]
                                    [--tool NAME] [--lease SECONDS]
                                    [--next TEXT] [--note TEXT] [--ttl SECONDS]
  perl scripts/agent_claim.pl write-guard [--worktree PATH] [--paths a,b,c]
                                    [--ttl SECONDS] [--json]

Claims are stored in <git-common-dir>/agent-claims/, shared by every worktree.
A claim is live within --ttl seconds (default 12h, or JAWNOS_CLAIM_TTL), while
its worktree exists, and while its pulse is inside its one-hour lease (3600s
in every phase; Domain/ClaimPulse.pm). Tools pulse
the claim they are working for; a crashed agent stops pulsing and goes stale
at the lease. `claim` sets phase working and pulses; `pulse --phase landing`
marks a queued landing's slower lease. claim refreshes the claim of the worktree it runs in.
When the checkout has scripts/agent_jobs.pl, claim also guards the slice on
the job board: an existing matching slice that is done or already claimed by
another agent/worktree/claim refuses with its id (--force overrides), a
matching open or own slice is linked, and when nothing matches claim creates
a slice job (title from --goal, paths and task) and links it. --job N links an
explicit slice (refused when done or held by someone else); --no-job skips the
slice guard. write-guard is the check agent_write.pl runs before a write: the
worktree must have an active claim carrying a live slice that is not done or
held by another agent.
--paths takes repo-relative files, directories or * globs; overlapping paths
conflict unless they are only the hot files listed in
docs/AGENTS-concurrency.md or test files (t/; reported as a hot overlap and
allowed), or only doc/prose paths (docs/, *.md, AGENTS.md, .agents/, LICENSE;
reported as a doc overlap and allowed), or both claims mark
their paths --shared (a recognized shared co-edit, reported as a shared
overlap). One-sided --shared does not admit overlap. release removes the caller's
own claim on this worktree (a scoped agent also owns a bare-label claim of its
client) and prefers that own claim when the worktree holds several; another
agent's claim needs --force (the refusal suggests --agent <owner>). --worktree
PATH removes the claim of that worktree with no owner check (the path the lander
and worktree_gc use);
prune removes stale ones. list is compact by default: only live claims, one line each
(id, task, agent, age, goal, paths), narrowed by --topic (free-text over id, task,
goal, next, note, agent, path, worktree and branch), --task or --paths (a live claim
sharing any of those paths); --within DURATION (30m, 12h, 2d or seconds) keeps
claims updated inside that window independently of the TTL and lists matching
stale claims compactly beside the live rows; --verbose or --full prints the full
board (claim details, stale claims, every worktree and the overlaps) and --limit
caps the rows (default 25; 0 means no cap). message leaves a note for a
claim id, task or agent; --priority high (default normal) appends the unread
note once to the recipient's next tool result, and --priority emergency
broadcasts it to every agent except the sender on its next tool result
(--to, default all, is kept only as the note's target record). inbox
prints messages addressed to this agent or this worktree's claims, newest first,
at most 10 by default (--limit N caps them, 0 means no cap; --all shows every
message). warn is the read-only
heads-up a write calls: it lists every other worktree's active claim that
overlaps --paths, with the claim id, so jawnos_write and jawnos_patch can say
who else is working on the file; it never refuses and ignores the claim of
--worktree (the writing worktree). A claim with --exclusive keeps its paths
exclusive even where hot, doc or test paths would be reported and allowed: an
overlap with it is refused unless forced.
--areas path#symbol or path#start-end narrows a claim inside one big file:
when both claims declare areas for the exact same file and every pair is
provably disjoint (different symbols, or non-overlapping line ranges), the
overlap is reported as an allowed area share; symbol-vs-range, glob paths
and any missing area keep the whole-file rule. check/warn accept --areas
too and otherwise inherit them from this worktree's own claim.
USAGE
	exit $code;
}

sub fail {
	my ($code, $msg) = @_;
	$msg =~ s/\n$//;
	print STDERR "agent_claim: $msg\n";
	exit $code;
}

sub git_run {
	my @args = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, 'git', @args) };
	return (127, '') unless $pid;
	close $in;
	local $/;
	my $text = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	my $code = $? >> 8;
	$text =~ s/\s+$//;
	return ($code, $text);
}

sub repo {
	my ($rc, $root) = git_run('rev-parse', '--show-toplevel');
	fail(2, 'not inside a git worktree') if $rc != 0 || !length $root;
	my ($crc, $common) = git_run('rev-parse', '--path-format=absolute', '--git-common-dir');
	if ($crc != 0 || $common !~ m{^/}) {
		($crc, $common) = git_run('rev-parse', '--git-common-dir');
		$common = abs_path($common) if $crc == 0 && defined $common && length $common && $common !~ m{^/};
	}
	fail(2, 'cannot find the git common dir') if $crc != 0 || !defined $common || !length $common;
	return (abs_path($root), abs_path($common));
}

sub claims_dir {
	my ($common) = @_;
	my $dir = "$common/$DIR_NAME";
	make_path($dir) unless -d $dir;
	return $dir;
}

sub with_lock {
	my ($dir, $code) = @_;
	open(my $fh, '>>', "$dir/$LOCK_NAME")
		or fail(2, "cannot open $dir/$LOCK_NAME: $!");
	flock($fh, LOCK_EX) or fail(2, "cannot lock $dir/$LOCK_NAME: $!");
	my @result = $code->();
	close $fh;
	return @result;
}

# UTF-8 bytes from argv -> Perl characters (see the note at GetOptions).
# Encode/decode consume their source, so always pass a copy.
sub claim_board_text {
	my ($s) = @_;
	return $s unless defined $s && !ref $s;
	return $s if utf8::is_utf8($s);
	my $copy = "$s";
	my $d = eval { decode('UTF-8', $copy, FB_CROAK) };
	return defined $d ? $d : $s;
}

# Repair mojibake (UTF-8 bytes read as Latin-1/cp1252 chars and encoded
# again). Only fires when the whole string round-trips cp1252 -> strict
# UTF-8 to something different; correct text is left alone. See
# agent_jobs.pl board_fix_mojibake.
sub claim_fix_mojibake {
	my ($s) = @_;
	return $s unless defined $s && !ref $s;
	for (1 .. 3) {
		last unless $s =~ /[^\x00-\x7F]/;
		my $src = $s;
		my $bytes = eval { encode('cp1252', $src, FB_CROAK) };
		if (!defined $bytes) { my $src2 = $s; $bytes = eval { encode('iso-8859-1', $src2, FB_CROAK) }; }
		last unless defined $bytes;
		my $raw = $bytes;
		my $fixed = eval { decode('UTF-8', $raw, FB_CROAK) };
		last unless defined $fixed && $fixed ne $s;
		$s = $fixed;
	}
	return $s;
}

sub claim_fix_deep {
	my ($v) = @_;
	my $n = 0;
	if (ref $v eq 'HASH') {
		for my $k (keys %{$v}) {
			if (ref $v->{$k}) { $n += claim_fix_deep($v->{$k}); }
			elsif (defined $v->{$k}) {
				my $f = claim_fix_mojibake("$v->{$k}");
				if ($f ne "$v->{$k}") { $v->{$k} = $f; $n++; }
			}
		}
	}
	elsif (ref $v eq 'ARRAY') {
		for my $e (@{$v}) {
			if (ref $e) { $n += claim_fix_deep($e); }
			elsif (defined $e) {
				my $f = claim_fix_mojibake("$e");
				if ($f ne "$e") { $e = $f; $n++; }
			}
		}
	}
	return $n;
}

sub read_claims {
	my ($dir) = @_;
	opendir(my $dh, $dir) or return ();
	my @claims;
	for my $name (sort readdir($dh)) {
		next unless $name =~ /^(\d+)\.json$/;
		my $id = $1;
		open(my $fh, '<', "$dir/$name") or next;
		local $/;
		my $text = <$fh>;
		close $fh;
		my $c = eval { $JSON_ONE->decode($text // '') };
		next unless ref $c eq 'HASH';
		claim_fix_deep($c);
		$c->{'id'} = $id unless defined $c->{'id'} && length $c->{'id'};
		$c->{'paths'} = [] unless ref $c->{'paths'} eq 'ARRAY';
		push @claims, $c;
	}
	closedir $dh;
	return @claims;
}

sub write_claim {
	my ($dir, $c) = @_;
	my $path = "$dir/$c->{'id'}.json";
	my $tmp  = "$path.$$.tmp";
	open(my $fh, '>', $tmp) or fail(2, "cannot write $tmp: $!");
	print $fh $JSON->encode($c);
	close($fh) or do { unlink $tmp; fail(2, "cannot close $tmp: $!") };
	unless (rename($tmp, $path)) {
		unlink $tmp;
		fail(2, "cannot rename $tmp: $!");
	}
	return $path;
}

sub messages_dir {
	my ($dir) = @_;
	my $mdir = "$dir/messages";
	make_path($mdir) unless -d $mdir;
	return $mdir;
}

# Every message command reads the whole messages dir, and JSON::PP needs
# seconds to decode the thousands of pretty-printed notes, so each file's
# decoded record is kept by content hash in <board>/.cache/messages.sto. An
# unchanged board is read, hashed and served from the cache (tens of
# milliseconds); a changed or new file is decoded again, a removed file leaves
# the cache. A foreign version, unreadable file or object-carrying record is
# ignored and rebuilt. Living in the board's .cache/ rather than inside the
# messages dir keeps it out of the <id>.json listing and leaves the messages
# directory listing and mtime the MCP board watcher uses untouched.
# A tampered cache file in a shared writable board dir must not revive objects
# or fire Storable thaw hooks: accept only plain data (hashes, arrays, scalars
# and JSON::PP booleans) after retrieve, otherwise ignore and rebuild.
sub cache_plain_data {
	my ($v, $depth) = @_;
	$depth = 0 unless defined $depth;
	return 0 if $depth > 32;
	return 1 if !defined $v || !ref $v;
	my $r = ref $v;
	return 1 if $r eq 'JSON::PP::Boolean';
	return 0 unless $r eq 'HASH' || $r eq 'ARRAY';
	if ($r eq 'HASH') {
		for my $k (keys %$v) {
			return 0 if ref $k;
			return 0 unless cache_plain_data($v->{$k}, $depth + 1);
		}
		return 1;
	}
	for my $e (@$v) { return 0 unless cache_plain_data($e, $depth + 1); }
	return 1;
}

sub read_dir_records {
	my ($dir, $final) = @_;
	opendir(my $dh, $dir) or return ();
	my (@names, %id_of);
	for my $name (sort readdir($dh)) {
		next unless $name =~ /^(\d+)\.json$/;
		$id_of{$name} = $1;
		push @names, $name;
	}
	closedir $dh;
	my $slug = $dir;
	$slug =~ s{/+$}{};
	my $parent = $slug;
	$parent =~ s{/[^/]+$}{};
	my ($base) = $slug =~ m{([^/]+)$};
	my $cdir = length $parent && $parent ne $slug ? "$parent/$CACHE_DIR" : "$dir/$CACHE_DIR";
	my $cache_path = "$cdir/" . (defined $base && length $base ? $base : 'records') . $CACHE_EXT;
	my $cache;
	if (-f $cache_path) {
		my $loaded = eval { retrieve($cache_path) };
		$cache = $loaded if ref $loaded eq 'HASH'
			&& ($loaded->{'version'} // '') eq cache_version()
			&& ref $loaded->{'records'} eq 'HASH'
			&& cache_plain_data($loaded);
	}
	my $old = $cache ? $cache->{'records'} : {};
	my (%records, @out);
	my $dirty = !$cache;
	for my $name (@names) {
		open(my $fh, '<', "$dir/$name") or next;
		local $/;
		my $text = <$fh>;
		close $fh;
		next unless defined $text;
		my $sha = sha1_hex($text);
		my $hit = $old->{$name};
		my $record;
		if (ref $hit eq 'HASH' && ($hit->{'sha'} // '') eq $sha && ref $hit->{'record'} eq 'HASH') {
			$record = $hit->{'record'};
		}
		else {
			my $j = eval { $JSON_ONE->decode($text) };
			next unless ref $j eq 'HASH';
			claim_fix_deep($j);
			$j->{'id'} = $id_of{$name} unless defined $j->{'id'} && length $j->{'id'};
			$final->($j) if ref $final eq 'CODE';
			$record = $j;
			$dirty = 1;
		}
		$records{$name} = { sha => $sha, record => $record };
		push @out, $record;
	}
	for my $name (keys %$old) {
		next if exists $records{$name};
		$dirty = 1;
		last;
	}
	if ($dirty && (-d $cdir || eval { make_path($cdir); 1 })) {
		my $tmp = "$cache_path.$$.tmp";
		if (eval { nstore({ version => cache_version(), records => \%records }, $tmp); 1 }) {
			rename($tmp, $cache_path) or unlink $tmp;
		}
		else {
			unlink $tmp;
		}
	}
	return @out;
}

sub read_messages {
	my ($dir) = @_;
	my $mdir = messages_dir($dir);
	return read_dir_records($mdir, undef);
}

# One message by id, read straight from its file instead of decoding the whole
# messages dir: a message send or reply only needs its parent note, not every
# note on the board. Tries the padded then the raw id, like the old scan.
sub read_message_by_id {
	my ($dir, $id) = @_;
	return undef unless defined $id && length $id && !ref $id;
	my $mdir = messages_dir($dir);
	my %seen;
	for my $cand (pad_id($id), "$id") {
		next unless defined $cand && length $cand && $cand =~ /^\d+$/;
		next if $seen{$cand}++;
		my $path = "$mdir/$cand.json";
		next unless -f $path;
		open(my $fh, '<', $path) or next;
		local $/;
		my $text = <$fh>;
		close $fh;
		my $m = eval { $JSON_ONE->decode($text // '') };
		next unless ref $m eq 'HASH';
		claim_fix_deep($m);
		$m->{'id'} = $cand unless defined $m->{'id'} && length $m->{'id'};
		return $m;
	}
	return undef;
}

# The next message id from the file names alone (the old path decoded every
# note just to find the largest id). User-defined in one place: the messages
# dir holds claim notes and team messages alike.
sub next_message_id {
	my ($dir) = @_;
	my $max = 0;
	my $mdir = messages_dir($dir);
	if (opendir(my $dh, $mdir)) {
		for my $name (readdir($dh)) {
			next unless $name =~ /^(\d+)\.json$/;
			$max = $1 if $1 > $max;
		}
		closedir $dh;
	}
	return sprintf('%08d', $max + 1);
}

sub write_message {
	my ($dir, $m) = @_;
	my $path = messages_dir($dir) . "/$m->{'id'}.json";
	my $tmp  = "$path.$$.tmp";
	open(my $fh, '>', $tmp) or fail(2, "cannot write $tmp: $!");
	print $fh $JSON->encode($m);
	close($fh) or do { unlink $tmp; fail(2, "cannot close $tmp: $!") };
	unless (rename($tmp, $path)) {
		unlink $tmp;
		fail(2, "cannot rename $tmp: $!");
	}
	return $path;
}

# repair-encoding: rewrite claim and message files stored with mojibake
# text. Reads already repair in memory (and the next write persists it);
# this cleans the stored files now for every other reader.
sub cmd_repair_encoding {
	my ($root, $common) = @_;
	my $dir = "$common/$DIR_NAME";
	my ($files, $strings) = (0, 0);
	with_lock($dir, sub {
		my $fix_dir = sub {
			my ($path, $write) = @_;
			return unless -d $path;
			opendir(my $dh, $path) or fail(2, "cannot open $path: $!");
			my @names = sort grep { /^\d+\.json$/ } readdir($dh);
			closedir $dh;
			for my $name (@names) {
				open(my $fh, '<', "$path/$name") or next;
				local $/;
				my $text = <$fh>;
				close $fh;
				my $rec = eval { $JSON_ONE->decode($text // '') };
				next unless ref $rec eq 'HASH';
				my $n = claim_fix_deep($rec);
				next unless $n;
				$rec->{'id'} = $1 if $name =~ /^(\d+)\.json$/ && !length($rec->{'id'} // '');
				$write->($rec);
				$files++; $strings += $n;
			}
		};
		$fix_dir->($dir, sub { write_claim($dir, $_[0]) });
		$fix_dir->("$dir/messages", sub { write_message($dir, $_[0]) });
	});
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, files => $files + 0, strings => $strings + 0 }), "\n";
		return;
	}
	print "repaired encoding in $files file(s), $strings string(s)\n";
}

sub ttl {
	my ($given) = @_;
	return int($given) if defined $given && $given =~ /^\d+$/;
	my $env = $ENV{'JAWNOS_CLAIM_TTL'};
	return int($env) if defined $env && $env =~ /^\d+$/;
	return $DEFAULT_TTL;
}

sub age_text {
	my ($s) = @_;
	$s = int($s || 0);
	return "${s}s" if $s < 60;
	my $m = int($s / 60);
	return "${m}m" if $m < 60;
	my $h = int($m / 60);
	return "${h}h" if $h < 48;
	return int($h / 24) . 'd';
}

# Parse a short duration ("90s", "30m", "12h", "2d" or a bare number of
# seconds) into seconds; undef when the text is not a positive duration.
sub parse_duration {
	my ($text) = @_;
	return undef unless defined $text && !ref $text;
	my $s = "$text";
	$s =~ s/^\s+|\s+$//g;
	return undef unless $s =~ /^(\d+(?:\.\d+)?)\s*([smhd]?)$/i;
	my ($n, $u) = ($1, lc($2 // 's'));
	my %mult = (s => 1, m => 60, h => 3600, d => 86400);
	my $sec = int($n * $mult{$u});
	return undef if $sec <= 0;
	return $sec;
}

sub stale_reason {
	my ($c, $ttl) = @_;
	my $wt = $c->{'worktree'};
	if (defined $wt && length $wt && !-d $wt) {
		return 'worktree gone';
	}
	my $updated = $c->{'updated'} // $c->{'started'} // 0;
	my $age = time - $updated;
	if ($age >= $ttl) {
		return 'age ' . age_text($age) . ' over ttl ' . age_text($ttl);
	}
	# A claim that has pulsed is a lease: it goes stale when the pulse stops,
	# not only at the 12h hard TTL. A legacy claim (no pulse, no lease_ttl)
	# keeps the old TTL-only rule so old board files read as they always did.
	my $pulse = $c->{'pulse'};
	if (defined $pulse && $pulse =~ /^\d+$/ || exists $c->{'lease_ttl'}) {
		my $phase = claim_pulse_phase($c);
		my $lease = claim_pulse_lease($c, $phase) // 0;
		my $at = defined $pulse && $pulse =~ /^\d+$/ ? int($pulse) : int($updated);
		my $pulse_age = time - $at;
		if ($lease > 0 && $pulse_age >= $lease) {
			return 'no pulse for ' . age_text($pulse_age) . ' over lease ' . age_text($lease)
				. " (phase $phase)";
		}
	}
	return '';
}

sub claim_pulse_phase {
	my ($c) = @_;
	my $p = ref $c eq 'HASH' ? ($c->{'phase'} // '') : '';
	return pulse_phase_ok($p) ? $p : 'working';
}

sub claim_pulse_has_lease {
	my ($c) = @_;
	return 0 unless ref $c eq 'HASH';
	return 1 if exists $c->{'pulse'} || exists $c->{'lease_ttl'};
	return 0;
}

sub claim_pulse_lease {
	my ($c, $phase) = @_;
	return undef unless claim_pulse_has_lease($c);
	my $n = ref $c eq 'HASH' ? $c->{'lease_ttl'} : undef;
	return int($n) if defined $n && $n =~ /^\d+$/ && $n > 0;
	return pulse_lease_default($phase);
}

sub default_agent {
	my $env = $ENV{'JAWNOS_AGENT'};
	return $env if defined $env && length $env;
	my $user = $ENV{'USER'} || $ENV{'LOGNAME'} || 'agent';
	my $host = eval { hostname() } || 'host';
	return "$user\@$host";
}

sub current_branch {
	my ($rc, $branch) = git_run('rev-parse', '--abbrev-ref', 'HEAD');
	return '' if $rc != 0 || !defined $branch || $branch eq 'HEAD';
	return $branch;
}

sub default_task {
	my ($root, $branch) = @_;
	my $t = defined $branch ? $branch : '';
	$t =~ s{^agent/}{};
	$t =~ s{[^A-Za-z0-9_.-]+}{-}g;
	$t =~ s{^-+|-+$}{}g;
	return $t if length $t && $t ne 'working' && $t ne 'main' && $t ne 'testing';
	my $b = basename($root);
	$b =~ s{[^A-Za-z0-9_.-]+}{-}g;
	return length $b ? $b : 'task';
}

sub norm_path {
	my ($p) = @_;
	$p = '' unless defined $p;
	$p =~ s/^\s+|\s+$//g;
	$p =~ s{^\./}{};
	$p =~ s{/+$}{};
	$p =~ s{/+}{/}g;
	return $p;
}

sub split_paths {
	my (@raw) = @_;
	my @out;
	for my $r (@raw) {
		next unless defined $r;
		for my $p (split /,/, $r) {
			$p = norm_path($p);
			push @out, $p if length $p;
		}
	}
	my %seen;
	return grep { !$seen{$_}++ } @out;
}

sub is_hot {
	my ($p) = @_;
	$p = norm_path($p);
	for my $e (@HOT_EXACT) { return 1 if $p eq $e }
	for my $pre (@HOT_PREFIX) { return 1 if index($p, $pre) == 0 }
	for my $re (@HOT_TEST) { return 1 if $p =~ $re }
	return 0;
}

sub glob_to_re {
	my ($g) = @_;
	my $re = join '', map {
		$_ eq '*' ? '.*' : $_ eq '?' ? '.' : quotemeta($_)
	} split //, $g;
	return qr/^$re$/;
}

sub is_prose {
	my ($p) = @_;
	$p = norm_path($p);
	return 1 if $p =~ /\.md$/;
	for my $e (@PROSE_EXACT) { return 1 if $p eq $e }
	for my $pre (@PROSE_PREFIX) { return 1 if index($p, $pre) == 0 }
	return 0;
}

sub path_hit {
	my ($a, $b) = @_;
	$a = norm_path($a);
	$b = norm_path($b);
	return 0 unless length $a && length $b;
	return 1 if $a eq $b;
	my $re_a = $a =~ /[*?]/ ? glob_to_re($a) : undef;
	my $re_b = $b =~ /[*?]/ ? glob_to_re($b) : undef;
	return 1 if $re_a && $b =~ $re_a;
	return 1 if $re_b && $a =~ $re_b;
	if (!defined $re_a && !defined $re_b) {
		return 1 if index($b, "$a/") == 0;
		return 1 if index($a, "$b/") == 0;
	}
	return 0;
}

sub claim_is_shared {
	my ($c) = @_;
	return $c->{'shared'} ? 1 : 0;
}

# --- Per-file claim areas -------------------------------------------------
# A claim may name the area of a file it will edit: --areas path#symbol or
# --areas path#start-end (1-based inclusive line range, on the base the two
# worktrees share). Areas only ever narrow a conflict, and only when BOTH
# claims declare areas for the exact same concrete file and every declared
# pair is provably disjoint: two different symbol names, or two line ranges
# that do not overlap. A symbol against a range, a glob or directory path, or
# a missing area on either side is never provable, so the pair falls back to
# today's whole-file rule (hard/hot/doc/shared/exclusive as before). Legacy
# claims carry no areas field and read exactly as they always did. The board
# coordinates intent; it does not prove the merge - the land queue still
# rebases and serializes, so an area claim that drifts into the other
# agent's symbol surfaces there, not in a silent overwrite.
sub parse_area_spec {
	my ($spec) = @_;
	return undef unless defined $spec && !ref $spec;
	my $s = "$spec";
	$s =~ s/^\s+|\s+$//g;
	return undef unless $s =~ /^([^#\s,]+)#([^#\s,]+)$/;
	my ($p, $a) = ($1, $2);
	$p = norm_path($p);
	return undef unless length $p && $p !~ /[*?]/;
	if ($a =~ /^[0-9-]+$/) {
		return undef unless $a =~ /^(\d+)(?:-(\d+))?$/;
		my ($lo, $hi) = ($1, defined $2 ? $2 : $1);
		return undef if $lo < 1 || $hi < $lo;
		$a = $hi > $lo ? "$lo-$hi" : "$lo";
	}
	return ($p, $a);
}

sub split_areas {
	my (@raw) = @_;
	my @out;
	for my $r (@raw) {
		next unless defined $r;
		for my $s (split /,/, $r) {
			$s =~ s/^\s+|\s+$//g;
			next unless length $s;
			my ($p, $a) = parse_area_spec($s);
			fail(2, "areas must be path#symbol or path#start-end for one file (got '$s')")
				unless defined $p;
			push @out, "$p#$a";
		}
	}
	my %seen;
	return grep { !$seen{$_}++ } @out;
}

sub claim_areas_of {
	my ($c) = @_;
	return (ref $c eq 'HASH' && ref $c->{'areas'} eq 'ARRAY') ? @{ $c->{'areas'} } : ();
}

sub areas_for_path {
	my ($c, $path) = @_;
	my $want = norm_path($path);
	my @out;
	for my $spec (claim_areas_of($c)) {
		my ($p, $a) = parse_area_spec($spec);
		push @out, $a if defined $p && $p eq $want;
	}
	return @out;
}

sub area_pair_disjoint {
	my ($a, $b) = @_;
	my $ra = ($a =~ /^(\d+)(?:-(\d+))?$/) ? [ $1, defined $2 ? $2 : $1 ] : undef;
	my $rb = ($b =~ /^(\d+)(?:-(\d+))?$/) ? [ $1, defined $2 ? $2 : $1 ] : undef;
	if ($ra && $rb) { return ($ra->[1] < $rb->[0] || $rb->[1] < $ra->[0]) ? 1 : 0 }
	return 0 if $ra || $rb;
	return ($a ne $b) ? 1 : 0;
}

# Returns (1, label) only when both claims declare areas for the same
# concrete file and every pair is provably disjoint; (0, '') otherwise.
sub areas_disjoint_pair {
	my ($a, $b, $p, $q) = @_;
	my $np = norm_path($p);
	return (0, '') unless $np eq norm_path($q);
	return (0, '') if $np =~ /[*?]/;
	my @aa = areas_for_path($a, $np);
	my @bb = areas_for_path($b, $np);
	return (0, '') unless @aa && @bb;
	for my $x (@aa) {
		for my $y (@bb) {
			return (0, '') unless area_pair_disjoint($x, $y);
		}
	}
	return (1, $p . ' areas ' . join('/', @aa) . ' vs ' . join('/', @bb) . ' (disjoint)');
}

sub claim_is_exclusive {
	my ($c) = @_;
	return $c->{'exclusive'} ? 1 : 0;
}

sub claim_overlaps {
	my ($a, $b) = @_;
	my (@hard, @hot, @shared, @task, @doc, @area);
	my @ap = @{ $a->{'paths'} || [] };
	my @bp = @{ $b->{'paths'} || [] };
	my $both_shared = claim_is_shared($a) && claim_is_shared($b);
	my $any_exclusive = claim_is_exclusive($a) || claim_is_exclusive($b);
	my %seen;
	for my $p (@ap) {
		for my $q (@bp) {
			next unless path_hit($p, $q);
			my $label = $p eq $q ? $p : "$p ~ $q";
			next if $seen{$label}++;
			my ($disjoint, $alabel) = areas_disjoint_pair($a, $b, $p, $q);
			if ($disjoint) {
				push @area, $alabel;
			} elsif ($any_exclusive) {
				push @hard, $label;
			} elsif ($both_shared) {
				push @shared, $label;
			} elsif (is_prose($p) && is_prose($q)) {
				push @doc, $label;
			} elsif (is_hot($p) && is_hot($q)) {
				push @hot, $label;
			} else {
				push @hard, $label;
			}
		}
	}
	my $at = $a->{'task'} // '';
	my $bt = $b->{'task'} // '';
	if (length $at && $at eq $bt) {
		my $aw = norm_path($a->{'worktree'} // '');
		my $bw = norm_path($b->{'worktree'} // '');
		if ($aw ne $bw) {
			if ($both_shared) {
				push @shared, "task $at";
			} else {
				push @task, "task $at";
			}
		}
	}
	return (\@hard, \@hot, \@shared, \@task, \@doc, \@area);
}

sub pad_id {
	my ($id) = @_;
	$id = '' unless defined $id;
	return sprintf('%08d', $id) if $id =~ /^\d+$/;
	return $id;
}

sub next_id {
	my ($claims) = @_;
	my $max = 0;
	for my $c (@$claims) {
		my $n = $c->{'id'};
		$max = $n if defined $n && $n =~ /^\d+$/ && $n > $max;
	}
	return sprintf('%08d', $max + 1);
}

sub print_conflict {
	my ($h, $label) = @_;
	my $o = $h->{'claim'};
	my @why = (@{ $h->{'paths'} || [] }, @{ $h->{'tasks'} || [] });
	printf "  %-16s %s  %s  %s\n", $label . ':', $o->{'id'} // '?', $o->{'agent'} // '?', $o->{'task'} // '?';
	print "    goal: $o->{'goal'}\n" if defined $o->{'goal'} && length $o->{'goal'};
	print "    why:  " . join(', ', @why) . "\n" if @why;
	print "    shared: yes (co-edit opt-in)\n" if $o->{'shared'};
	print "    exclusive: yes (overlap refused)\n" if $o->{'exclusive'};
	my @oareas = claim_areas_of($o);
	print '    areas: ' . join(', ', @oareas) . "\n" if @oareas;
	print "    worktree: $o->{'worktree'}\n" if defined $o->{'worktree'} && length $o->{'worktree'};
}

# The job board writer beside this checkout. A fixture repo without the script
# (or an older copy without guard) skips slice linking rather than failing.
sub jobs_script_for {
	my ($root) = @_;
	return '' unless defined $root && length $root;
	# A sibling checkout (jawnos-website, junderground and
	# thejunderground.com, roots or their *-worktrees) carries no
	# scripts/agent_jobs.pl of its own; the house script beside this one runs
	# from the checkout's cwd and keeps that checkout's own board. Any other
	# checkout (a fixture repo, a jawnos worktree) keeps the claim-only
	# behaviour when it has no jobs script of its own.
	my $script_dir = dirname(abs_path($0) // $0);
	my $sibling = ($root =~ m{/(?:jawnos-website|junderground(?:-worktrees)?|thejunderground\.com(?:-worktrees)?)(?:/|$)}) ? 1 : 0;
	my @cand = ("$root/scripts/agent_jobs.pl");
	push @cand, "$script_dir/agent_jobs.pl" if $sibling;
	for my $p (@cand) {
		next unless -f $p;
		open(my $fh, '<', $p) or next;
		local $/;
		my $text = <$fh>;
		close $fh;
		return $p if defined $text && $text =~ /cmd eq 'guard'/;
	}
	return '';
}

sub run_jobs_json {
	my ($root, $script, @args) = @_;
	my $cwd = getcwd();
	chdir $root or return (2, undef, "cannot chdir $root: $!");
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, $^X, $script, @args) };
	unless ($pid) {
		chdir $cwd;
		return (127, undef, 'could not start agent_jobs.pl');
	}
	close $in;
	local $/;
	my $text = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	my $code = $? >> 8;
	chdir $cwd or die "chdir back to $cwd: $!";
	my $data = eval { $JSON_ONE->decode($text) };
	return ($code, (ref $data eq 'HASH' ? $data : undef), $text . $e);
}

# The write guard: this worktree must hold an active claim linked to a live
# slice job that is not done and not held by another agent/worktree/claim.
sub cmd_write_guard {
	my ($root, $common) = @_;
	my $dir = claims_dir($common);
	my $command = 'perl scripts/agent_claim.pl claim --goal "..." --paths ...';
	my $wt = defined $opt{'worktree'} && length $opt{'worktree'} ? $opt{'worktree'} : $root;
	my $ttl = ttl($opt{'ttl'});
	my $failed = sub {
		my ($msg) = @_;
		if ($opt{'json'}) {
			print $JSON_OUT->encode({ ok => JSON::PP::false, error => $msg }), "\n";
			exit 1;
		}
		fail(1, $msg);
	};
	my @claims = read_claims($dir);
	my ($mine) = grep {
		norm_path($_->{'worktree'} // '') eq norm_path($wt) && !stale_reason($_, $ttl)
	} @claims;
	$failed->("no active claim for $wt; create a job and claim it: $command (the claim creates or links the slice job)") unless $mine;
	my $job_id = defined $mine->{'job_id'} && length $mine->{'job_id'} ? pad_id($mine->{'job_id'}) : '';
	$failed->("claim $mine->{'id'} has no linked slice; create a job and claim it: run $command (or agent_jobs.pl post then claim --job N)") unless length $job_id;
	my $script = jobs_script_for($wt);
	$failed->('scripts/agent_jobs.pl is missing; cannot verify the claimed slice') unless length $script;
	my ($code, $data, $raw) = run_jobs_json($wt, $script, 'guard', '--job', $job_id,
		'--agent', ($mine->{'agent'} // ''), '--worktree', $wt, '--claim', $mine->{'id'}, '--json');
	if ($code != 0 || ref $data ne 'HASH' || !$data->{'ok'}) {
		my $why = (ref $data eq 'HASH' && defined $data->{'reason'} && length $data->{'reason'})
			? $data->{'reason'}
			: (defined $raw && $raw =~ /\S/ ? $raw : "job board guard failed (exit $code)");
		$failed->($why);
	}
	my $job = ref $data->{'job'} eq 'HASH' ? $data->{'job'} : {};
	my $jst = lc($job->{'status'} // 'open');
	$failed->("slice $job_id is still open; take it first: perl scripts/agent_jobs.pl take --id $job_id")
		if $jst eq 'open';
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true,
			claim => { id => ($mine->{'id'} // ''), agent => ($mine->{'agent'} // ''),
				task => ($mine->{'task'} // ''), job_id => $job_id },
			job => $job }), "\n";
		exit 0;
	}
	print "claim $mine->{'id'} links slice $job_id",
		(length($job->{'title'} // '') ? "  $job->{'title'}" : ''), "\n";
	exit 0;
}

# When an explicit --job replaces a slice this claim auto-posted earlier (a
# claim-guard "job" slice), delete that stray slice if it is still open and
# only ours, so re-claiming with the real slice does not leave a duplicate.
sub cleanup_claim_stray_slice {
	my ($root, $common, $explicit_job, $claim, $pre_mine, $keep_job, $jobs_script) = @_;
	return '' unless defined $explicit_job && length $explicit_job;
	return '' unless ref $pre_mine eq 'HASH';
	my $old = defined $pre_mine->{'job_id'} && length $pre_mine->{'job_id'} ? pad_id($pre_mine->{'job_id'}) : '';
	return '' unless length $old;
	return '' if defined $keep_job && length $keep_job && pad_id($keep_job) eq $old;
	my $jdir = "$common/$DIR_NAME/jobs";
	my $jpath = "$jdir/$old.json";
	return '' unless -f $jpath;
	my $job = eval {
		open(my $fh, '<:raw', $jpath) or die $!;
		local $/;
		my $d = <$fh>;
		close $fh;
		JSON::PP->new->utf8->decode($d);
	};
	return '' unless ref $job eq 'HASH';
	return '' if lc($job->{'status'} // 'open') eq 'done';
	return '' unless (($job->{'generated_by'} // '') eq 'claim');
	# Only a slice still held by this very claim (never someone else's work).
	my $cid = pad_id($claim->{'id'} // '');
	my $jcid = defined $job->{'claim_id'} && length $job->{'claim_id'} ? pad_id($job->{'claim_id'}) : '';
	return '' if length $jcid && $jcid ne $cid;
	my $cby = $job->{'claimed_by'} // '';
	return '' if length $cby && !same_claim_owner($cby, $claim->{'agent'} // '');
	# Another live claim referencing it: leave it alone.
	for my $other (read_claims("$common/$DIR_NAME")) {
		next if ($other->{'id'} // '') eq ($claim->{'id'} // '');
		next if stale_reason($other, $DEFAULT_TTL);
		my $oj = defined $other->{'job_id'} && length $other->{'job_id'} ? pad_id($other->{'job_id'}) : '';
		return '' if length $oj && $oj eq $old;
	}
	return '' unless $jobs_script && length $jobs_script;
	my ($code, $data) = run_jobs_json($root, $jobs_script, 'delete', '--id', $old,
		'--agent', ($claim->{'agent'} // ''), '--json');
	return ($code == 0 && ref $data eq 'HASH' && $data->{'ok'}) ? $old : '';
}

sub cmd_claim {
	my ($root, $common) = @_;
	my $dir    = claims_dir($common);
	my $ttl    = ttl($opt{'ttl'});
	my $agent  = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : default_agent();
	my $branch = current_branch();
	my $task   = defined $opt{'task'} && length $opt{'task'} ? $opt{'task'} : default_task($root, $branch);
	$task =~ s{[^A-Za-z0-9_.-]+}{-}g;
	my $paths_given = (defined $opt{'paths'} && @{ $opt{'paths'} }) ? 1 : 0;
	my @paths = split_paths(@{ $opt{'paths'} || [] });
	my $areas_given = defined $opt{'areas'} ? 1 : 0;
	my @areas = $areas_given ? split_areas(@{ $opt{'areas'} || [] }) : ();

	# Before claiming, guard the slice on the job board. Runs outside the claim
	# lock because agent_jobs.pl takes the same board lock. Fixture repos without
	# a guard-capable agent_jobs.pl keep the claim-only behaviour.
	my $jobs_script = jobs_script_for($root);
	my $slice_mode = ($jobs_script && !$opt{'no_job'}) ? 1 : 0;
	my $explicit_job = defined $opt{'job'} && length $opt{'job'} ? pad_id($opt{'job'}) : undef;
	my $guard_wt = $root;
	my $guard_claim_id;
	my ($pre_mine, $pre_existing);
	my ($slice_action, $slice_job_id, $slice_force, $slice_guard_args, $want_job, $slice_shared);
	if ($slice_mode) {
		my @pre = read_claims($dir);
		if (defined $opt{'id'} && length $opt{'id'}) {
			my $pid = pad_id($opt{'id'});
			($pre_mine) = grep { ($_->{'id'} // '') eq $pid } @pre;
		}
		else {
			($pre_mine) = grep { norm_path($_->{'worktree'} // '') eq norm_path($root) } @pre;
		}
		$pre_existing = $pre_mine ? 1 : 0;
		$guard_wt = ($pre_mine && length($pre_mine->{'worktree'} // '')) ? $pre_mine->{'worktree'} : $root;
		$guard_claim_id = $pre_mine ? ($pre_mine->{'id'} // undef) : undef;
		$want_job = $explicit_job;
		$want_job = pad_id($pre_mine->{'job_id'})
			if !defined $want_job && $pre_mine && defined $pre_mine->{'job_id'} && length $pre_mine->{'job_id'};
		my @gargv = ('guard', '--agent', $agent, '--worktree', $guard_wt, '--json');
		push @gargv, '--claim', $guard_claim_id if defined $guard_claim_id && length $guard_claim_id;
		push @gargv, '--force' if $opt{'force'};
		# Pass the claim's shared co-edit opt-in to the slice guard so a NEW
		# shared claim is recognised before its record reaches disk (the guard
		# reads the stored flag only for an existing claim).
		my $guard_shared = defined $opt{'shared'}
			? ($opt{'shared'} ? 1 : 0)
			: ($pre_mine ? ($pre_mine->{'shared'} ? 1 : 0) : 0);
		push @gargv, '--shared' if $guard_shared;
		$slice_shared = $guard_shared;
		push @gargv, '--thread', "$opt{'thread'}" if defined $opt{'thread'} && length $opt{'thread'};
		if (defined $want_job && length $want_job) {
			push @gargv, '--job', $want_job;
		}
		else {
			my $goal = defined $opt{'goal'} && length $opt{'goal'} ? $opt{'goal'}
				: ($pre_mine ? ($pre_mine->{'goal'} // '') : '');
			my $body = defined $opt{'next'} ? $opt{'next'} : (defined $opt{'note'} ? $opt{'note'} : '');
			push @gargv, '--title', $goal if length $goal;
			push @gargv, '--body', $body if length $body;
			push @gargv, '--paths', join(',', @paths) if @paths;
		push @gargv, '--areas', join(',', @areas) if @areas;
			push @gargv, '--task', $task if length $task;
		}
		$slice_guard_args = [@gargv];
		my ($gcode, $gdata, $graw) = run_jobs_json($root, $jobs_script, @gargv);
		if (ref $gdata ne 'HASH') {
			fail(1, 'job board guard failed: ' . (defined $graw && $graw =~ /\S/ ? $graw : "exit $gcode"));
		}
		my $gaction = $gdata->{'action'} // 'refuse';
		if ($gcode != 0 || $gaction eq 'refuse') {
			my @blockers = @{ $gdata->{'blockers'} || [] };
			my $msg = join('; ', map {
				($_->{'reason'} // "slice $_->{'id'}")
					. (defined $_->{'title'} && length $_->{'title'} ? " ($_->{'title'})" : '')
			} @blockers);
			$msg = 'this slice already exists on the job board' unless length $msg;
			fail(1, "$msg; take the existing slice, coordinate with its holder, or pass --force to claim anyway");
		}
		if ($gaction eq 'use') {
			my $jid = ref $gdata->{'job'} eq 'HASH' ? ($gdata->{'job'}{'id'} // '') : '';
			fail(1, 'job board guard returned use without a job id') unless length $jid;
			$slice_action = 'use';
			$slice_job_id = pad_id($jid);
		}
		elsif ($gaction eq 'post') {
			$slice_action = 'post';
		}
		elsif ($gaction eq 'force') {
			if (defined $want_job && length $want_job) {
				$slice_action = 'use';
				$slice_job_id = pad_id($want_job);
			}
			else {
				$slice_action = 'post';
			}
			$slice_force = 1;
		}
		else {
			fail(1, "job board guard returned an unknown action '$gaction'");
		}
	}

	my ($status, $claim, $hard, $hot, $shared, $doc, $area_tmp);
	with_lock($dir, sub {
		my @claims = read_claims($dir);
		my $mine;
		if (defined $opt{'id'} && length $opt{'id'}) {
			my $id = pad_id($opt{'id'});
			($mine) = grep { ($_->{'id'} // '') eq $id } @claims;
			fail(1, "no claim $id") unless $mine;
			if (!same_claim_owner($mine->{'agent'} // '', $agent) && !$opt{'force'}) {
				fail(1, "claim $id belongs to " . ($mine->{'agent'} // '?') . '; pass --force to take it');
			}
		} else {
			($mine) = grep { norm_path($_->{'worktree'} // '') eq norm_path($root) } @claims;
			if ($mine && !same_claim_owner($mine->{'agent'} // '', $agent) && !$opt{'force'}) {
				fail(1, 'this worktree is already claimed by ' . ($mine->{'agent'} // '?')
					. " ($mine->{'id'}); use another worktree or --force");
			}
		}
		my $any_field = defined $opt{'goal'} || $paths_given || $areas_given
			|| defined $opt{'next'} || defined $opt{'note'} || defined $opt{'task'}
			|| defined $opt{'shared'} || defined $opt{'exclusive'};
		fail(2, 'claim wants --goal "what you are doing" (and usually --paths)') if !$mine && !$any_field && !length($opt{'goal'} // '');

		my $by_id = defined $opt{'id'} && length $opt{'id'};
		my $id = $mine ? $mine->{'id'} : next_id(\@claims);
		my %c = $mine ? %$mine : ();
		$c{'id'}       = $id;
		# A scope-less call must not strip a stored scoped agent id; a scoped
		# call upgrading a bare-label claim keeps its own scoped id.
		$c{'agent'}    = (length($mine->{'agent'} // '')
			&& claim_agent_base($mine->{'agent'}) ne $mine->{'agent'}
			&& claim_agent_base($agent) eq $agent) ? $mine->{'agent'} : $agent;
		$c{'task'}     = ($by_id && $mine && !defined $opt{'task'}) ? ($mine->{'task'} // $task) : $task;
		$c{'goal'}     = defined $opt{'goal'} ? $opt{'goal'} : ($mine ? ($mine->{'goal'} // '') : '');
		$c{'paths'}    = $paths_given ? \@paths : ($mine && ref $mine->{'paths'} eq 'ARRAY' ? $mine->{'paths'} : []);
		if ($areas_given) {
			if (@areas) { $c{'areas'} = \@areas } else { delete $c{'areas'} }
		}
		$c{'note'}     = defined $opt{'note'} ? $opt{'note'} : ($mine ? ($mine->{'note'} // '') : '');
		$c{'next'}     = defined $opt{'next'} ? $opt{'next'} : ($mine ? ($mine->{'next'} // '') : '');
		$c{'shared'}   = defined $opt{'shared'}
			? ($opt{'shared'} ? 1 : 0)
			: ($mine ? ($mine->{'shared'} ? 1 : 0) : 0);
		$c{'exclusive'} = defined $opt{'exclusive'}
			? ($opt{'exclusive'} ? 1 : 0)
			: ($mine ? ($mine->{'exclusive'} ? 1 : 0) : 0);
		$c{'branch'}   = $branch if length $branch && !$by_id;
		$c{'worktree'} = $root unless $by_id && $mine;
		$c{'pid'}      = $$;
		$c{'started'}  = $mine ? ($mine->{'started'} // time) : time;
		my $now = time;
		# claim refreshes the lease: a claim without a pulse is a legacy claim,
		# but a refresh is the owner speaking, so start its pulse and lease now.
		my $phase = defined $opt{'phase'} && pulse_phase_ok($opt{'phase'})
			? $opt{'phase'}
			: ($mine ? claim_pulse_phase($mine) : 'working');
		if (defined $opt{'phase'} && length $opt{'phase'} && !pulse_phase_ok($opt{'phase'})) {
			fail(2, 'phase must be working, landing, blocked or review');
		}
		$c{'phase'} = $phase;
		$c{'lease_ttl'} = (defined $opt{'lease'} && $opt{'lease'} =~ /^\d+$/ && $opt{'lease'} > 0)
			? int($opt{'lease'}) : pulse_lease_default($phase);
		$c{'pulse'} = $now;
		$c{'pulse_count'} = (($c{'pulse_count'} // 0) + 1);
		$c{'phase_since'} = $now if !$mine || claim_pulse_phase($mine) ne $phase || !defined $mine->{'phase_since'};
		$c{'last_pulse_tool'} = $opt{'tool'} if defined $opt{'tool'} && length $opt{'tool'};
		$c{'ticket'} = $opt{'ticket'} if defined $opt{'ticket'} && length $opt{'ticket'};
		$c{'updated'}  = $now;
		$c{'job_id'}   = $slice_job_id if defined $slice_job_id && length $slice_job_id;

		fail(2, 'claim needs a non-empty --goal') if !length($c{'goal'} // '');

		my (@hard, @hot, @shared, @doc, @area);
		for my $other (@claims) {
			next if ($other->{'id'} // '') eq $id;
			next if stale_reason($other, $ttl);
			my ($h, $w, $s, $t, $d, $ar) = claim_overlaps(\%c, $other);
			push @hard, { claim => $other, paths => $h, tasks => $t } if @$h || @$t;
			push @hot,  { claim => $other, paths => $w } if @$w;
			push @shared, { claim => $other, paths => $s } if @$s;
			push @doc, { claim => $other, paths => $d } if @$d;
			push @area, { claim => $other, paths => $ar } if @$ar;
		}
		if (@hard && !$opt{'force'}) {
			($status, $claim, $hard, $hot, $shared, $doc, $area_tmp) = ('refused', \%c, \@hard, \@hot, \@shared, \@doc, \@area);
			return;
		}
		delete $c{'override'};
		$c{'override'} = [ map { $_->{'claim'}{'id'} } @hard ] if @hard;
		write_claim($dir, \%c);
		($status, $claim, $hard, $hot, $shared, $doc, $area_tmp) = ('ok', \%c, \@hard, \@hot, \@shared, \@doc, \@area);
	});

	my $slice_posted;
	my $stray_deleted = '';
	if ($status eq 'ok' && $slice_mode && defined $slice_action) {
		my $need_post = (!defined $slice_job_id || !length $slice_job_id) && $slice_action eq 'post';
		if ($need_post) {
			my $post_title = defined $opt{'goal'} && length $opt{'goal'} ? $opt{'goal'} : ($claim->{'goal'} // 'slice');
			$post_title =~ s/^\s+|\s+$//g;
			$post_title = substr($post_title, 0, 200) if length($post_title) > 200;
			my @pargv = ('post', '--title', $post_title, '--task', ($claim->{'task'} // $task),
				'--label', 'job', '--generated-by', 'claim', '--agent', ($claim->{'agent'} // $agent), '--json');
			push @pargv, '--paths', join(',', @{ $claim->{'paths'} || [] }) if @{ $claim->{'paths'} || [] };
			my $pbody = ($claim->{'note'} // '') || ($claim->{'next'} // '');
			push @pargv, '--body', $pbody if length $pbody;
			push @pargv, '--allow-duplicate' if $slice_force;
			my ($pcode, $pdata, $praw) = run_jobs_json($root, $jobs_script, @pargv);
			if ($pcode == 0 && ref $pdata eq 'HASH' && ref $pdata->{'job'} eq 'HASH'
				&& length($pdata->{'job'}{'id'} // '')) {
				$slice_job_id = pad_id($pdata->{'job'}{'id'});
				$slice_posted = $slice_job_id;
			}
			else {
				# A concurrent post won the race: re-run the guard to use or refuse it.
				my ($rcode, $rdata) = run_jobs_json($root, $jobs_script, @{ $slice_guard_args || [] });
				my $jid = ref $rdata eq 'HASH' && ref $rdata->{'job'} eq 'HASH' ? ($rdata->{'job'}{'id'} // '') : '';
				if ($rcode == 0 && length $jid) {
					$slice_job_id = pad_id($jid);
				}
				else {
					unlink "$dir/$claim->{'id'}.json" unless $pre_existing;
					fail(1, 'could not post or link a slice job: '
						. (defined $praw && $praw =~ /\S/ ? $praw : "exit $pcode"));
				}
			}
			$claim->{'job_id'} = $slice_job_id;
			with_lock($dir, sub { write_claim($dir, $claim) });
		}
		my @targv = ('take', '--id', $slice_job_id, '--claim', ($claim->{'id'} // ''),
			'--agent', ($claim->{'agent'} // $agent), '--json');
		push @targv, '--shared' if $slice_shared;
		push @targv, '--thread', "$opt{'thread'}" if defined $opt{'thread'} && length $opt{'thread'};
		push @targv, '--force' if $slice_force;
		my ($tcode, $tdata, $traw) = run_jobs_json($root, $jobs_script, @targv);
		if ($tcode != 0 || ref $tdata ne 'HASH' || !$tdata->{'ok'}) {
			my $why = (ref $tdata eq 'HASH' && defined $tdata->{'message'}) ? $tdata->{'message'}
				: (defined $traw && $traw =~ /\S/ ? $traw : "exit $tcode");
			unlink "$dir/$claim->{'id'}.json" unless $pre_existing;
			fail(1, "could not take slice $slice_job_id: $why");
		}
		$claim->{'job_id'} = $slice_job_id;
		# Pin the link to disk: an explicit --job or a slice the guard reuses
		# skips the post branch above, and write-guard reads job_id from here.
		with_lock($dir, sub { write_claim($dir, $claim) });
	}
	if ($status eq 'ok' && $slice_mode && defined $explicit_job && length $explicit_job) {
		$stray_deleted = cleanup_claim_stray_slice($root, $common, $explicit_job,
			$claim, $pre_mine, $slice_job_id, $jobs_script);
	}

	if ($opt{'json'}) {
		print $JSON_OUT->encode({
			ok     => $status eq 'ok' ? JSON::PP::true : JSON::PP::false,
			claim  => $claim,
			hot    => $hot,
			doc    => $doc,
			shared => $shared,
			area   => $area_tmp,
			hard   => $hard,
		}), "\n";
		exit($status eq 'ok' ? 0 : 1);
	}

	if ($status eq 'refused') {
		print "refused: this claim overlaps an active claim\n";
		print_conflict($_, 'overlaps') for @$hard;
		print_conflict($_, 'shares hot path') for @$hot;
		print_conflict($_, 'shares doc path') for @$doc;
		print_conflict($_, 'shares shared path') for @$shared;
		print_conflict($_, 'shares disjoint area') for @$area_tmp;
		print "  Coordinate with that claim's agent, narrow --paths, or pass --force to claim anyway.\n";
		if (grep { $_->{'claim'}{'exclusive'} } @$hard) {
			print "  A holder marked its paths --exclusive; overlap is refused until it releases (or pass --force).\n";
		}
		if (grep { $_->{'claim'}{'shared'} } @$hard) {
			print "  A holder marks its paths shared; pass --shared to co-edit if you both agree.\n";
		}
		exit 1;
	}
	print 'claimed ', $claim->{'id'}, '  ', $claim->{'task'}, '  ', $claim->{'agent'}, "\n";
	print "  goal: $claim->{'goal'}\n" if length($claim->{'goal'} // '');
	print "  next: $claim->{'next'}\n" if length($claim->{'next'} // '');
	if (defined $claim->{'job_id'} && length $claim->{'job_id'}) {
		print "  slice: $claim->{'job_id'}", ($slice_posted ? ' (created)' : ''), "\n";
	}
	print "  removed stray slice $stray_deleted\n" if length $stray_deleted;
	my $lease = claim_pulse_lease($claim, claim_pulse_phase($claim));
	print '  phase: ', claim_pulse_phase($claim),
		(defined $lease ? ' (lease ' . age_text($lease) . ', pulse refreshes while the agent works)' : ' (no lease yet)'), "\n";
	print "  shared: yes (co-edit opt-in)\n" if $claim->{'shared'};
	print "  exclusive: yes (no overlap until released)\n" if $claim->{'exclusive'};
	print '  paths: ', join(', ', @{ $claim->{'paths'} || [] }), "\n" if @{ $claim->{'paths'} || [] };
	my @claim_areas = claim_areas_of($claim);
	print '  areas: ', join(', ', @claim_areas), "\n" if @claim_areas;
	print_conflict($_, 'shares hot path') for @$hot;
	print_conflict($_, 'shares doc path') for @$doc;
	print_conflict($_, 'shares shared path') for @$shared;
	print_conflict($_, 'shares disjoint area') for @$area_tmp;
	print '  override: claimed over ', join(', ', map { $_->{'claim'}{'id'} } @$hard), "\n" if @$hard;
	exit 0;
}

sub worktree_rows {
	my ($active) = @_;
	my ($rc, $out) = git_run('worktree', 'list', '--porcelain');
	my @rows;
	my $cur;
	for my $line (split /\n/, $out) {
		if ($line =~ /^worktree\s+(.+)$/) {
			$cur = { path => norm_path($1), branch => '', primary => (@rows ? 0 : 1) };
			push @rows, $cur;
		} elsif ($line =~ /^branch\s+refs\/heads\/(.+)$/ && $cur) {
			$cur->{'branch'} = $1;
		}
	}
	for my $row (@rows) {
		my ($claim) = grep { norm_path($_->{'worktree'} // '') eq $row->{'path'} } @$active;
		$row->{'claim'} = $claim ? $claim->{'id'}    : undef;
		$row->{'agent'} = $claim ? $claim->{'agent'} : undef;
		$row->{'name'}  = $claim ? $claim->{'name'}  : undef;
		$row->{'goal'}  = $claim ? $claim->{'goal'}  : undef;
		$row->{'task'}  = $claim ? $claim->{'task'}  : undef;
	}
	return sort { (basename($a->{'path'}) cmp basename($b->{'path'})) || ($a->{'path'} cmp $b->{'path'}) } @rows;
}

sub compute_overlaps {
	my ($claims) = @_;
	my @out;
	for my $i (0 .. $#$claims) {
		for my $j ($i + 1 .. $#$claims) {
			my ($h, $w, $s, $t, $d, $ar) = claim_overlaps($claims->[$i], $claims->[$j]);
			# Name the pair by claim id so the board lines read the same
			# whichever order the claims were sorted into.
			my ($ai, $bi) = (($claims->[$i]{'id'} // ''), ($claims->[$j]{'id'} // ''));
			($ai, $bi) = ($bi, $ai) if ($ai // '') gt ($bi // '');
			if (@$h || @$t) {
				push @out, { kind => 'hard', a => $ai, b => $bi, paths => $h, tasks => $t };
			}
			if (@$w) {
				push @out, { kind => 'hot', a => $ai, b => $bi, paths => $w };
			}
			if (@$d) {
				push @out, { kind => 'doc', a => $ai, b => $bi, paths => $d };
			}
			if (@$s) {
				push @out, { kind => 'shared', a => $ai, b => $bi, paths => $s };
			}
			if (@$ar) {
				push @out, { kind => 'area', a => $ai, b => $bi, paths => $ar };
			}
		}
	}
	return @out;
}

sub list_topic_match {
	my ($c, $paths, $task, $terms, $within) = @_;
	if (defined $within && ($c->{'age'} // 0) > $within) { return 0; }
	if (@$paths) {
		my $hit = 0;
		for my $p (@$paths) {
			for my $q (@{ $c->{'paths'} || [] }) {
				if (path_hit($p, $q)) { $hit = 1; last }
			}
			last if $hit;
		}
		return 0 unless $hit;
	}
	if (length $task) {
		return 0 unless index(lc($c->{'task'} // ''), $task) >= 0;
	}
	if (@$terms) {
		my $hay = lc join(' ', grep { defined && length } map { defined $_ && !ref $_ ? "$_" : '' } (
			$c->{'id'}, $c->{'task'}, $c->{'goal'}, $c->{'next'}, $c->{'note'},
			$c->{'agent'}, $c->{'name'}, $c->{'worktree'}, $c->{'branch'},
			@{ (ref $c->{'paths'} eq 'ARRAY') ? $c->{'paths'} : [] },
		));
		for my $t (@$terms) {
			return 0 if index($hay, $t) < 0;
		}
	}
	return 1;
}

sub compact_claim_line {
	my ($c, $extra) = @_;
	my $goal = defined $c->{'goal'} ? "$c->{'goal'}" : '';
	$goal =~ s/\s+/ /g;
	$goal = substr($goal, 0, 80) . '...' if length $goal > 83;
	my @p = @{ (ref $c->{'paths'} eq 'ARRAY') ? $c->{'paths'} : [] };
	my $ptxt = '';
	if (@p) {
		my @show = @p > 4 ? @p[0 .. 3] : @p;
		$ptxt = '  paths: ' . join(', ', @show) . (@p > 4 ? ' +' . (@p - 4) : '');
	}
	my $flags = '';
	$flags .= ' [shared]' if $c->{'shared'};
	$flags .= ' [exclusive]' if $c->{'exclusive'};
	my @careas = claim_areas_of($c);
	$flags .= ' [areas: ' . join(',', @careas) . ']' if @careas;
	return '  ' . ($c->{'id'} // '?') . '  ' . ($c->{'task'} // '?') . '  ' . claim_agent_label($c)
		. '  ' . age_text($c->{'age'} // 0) . ' ago' . $flags
		. (defined $extra && length $extra ? $extra : '')
		. (length $goal ? "  $goal" : '') . $ptxt;
}

sub cmd_list {
	my ($root, $common) = @_;
	my $dir = claims_dir($common);
	my $ttl = ttl($opt{'ttl'});
	my @claims = sort {
		($b->{'updated'} // 0) <=> ($a->{'updated'} // 0) || ($a->{'id'} // '') cmp ($b->{'id'} // '')
	} read_claims($dir);
	# Carry each agent's human-readable name on its claim row (when it has
	# taken one) so every listing below shows the name, not the raw id.
	my $by_agent = agent_name_map($common);
	for my $c (@claims) {
		my $n = $by_agent->{ $c->{'agent'} // '' };
		$c->{'name'} = $n if defined $n && length $n;
	}
	my (@active, @stale);
	my $now = time;
	for my $c (@claims) {
		my $r = stale_reason($c, $ttl);
		my $phase = claim_pulse_phase($c);
		my $lease = claim_pulse_lease($c, $phase);
		$c->{'stale_reason'} = $r;
		$c->{'age'} = $now - ($c->{'updated'} // 0);
		# A legacy claim (no pulse, no lease_ttl) has no lease: the board must not
		# show a working lease or 0 left for a claim that never leased.
		if (defined $lease) {
			my $pulse = (defined $c->{'pulse'} && $c->{'pulse'} =~ /^\d+$/) ? int($c->{'pulse'}) : ($c->{'updated'} // $c->{'started'} // 0);
			my $pulse_age = $now - $pulse;
			$c->{'phase'} = $phase;
			$c->{'lease_ttl'} = $lease;
			$c->{'pulse_age'} = $pulse_age;
			$c->{'lease_remaining'} = ($pulse_age >= $lease ? 0 : int($lease - $pulse_age));
		}
		else {
			delete @{$c}{qw(lease_ttl pulse_age lease_remaining)};
			$c->{'phase'} = '';
		}
		$c->{'pulse_stale'} = (defined $c->{'stale_reason'} && $c->{'stale_reason'} =~ /^no pulse/) ? 1 : 0;
		if ($r) { push @stale, $c } else { push @active, $c }
	}
	my @filter_paths = split_paths(@{ $opt{'paths'} || [] });
	my $filter_task = defined $opt{'task'} && length $opt{'task'} ? lc("$opt{'task'}") : '';
	my @terms = grep { length } split /\s+/, lc(defined $opt{'topic'} ? "$opt{'topic'}" : '');
	my $within;
	if (defined $opt{'within'} && length $opt{'within'}) {
		$within = parse_duration($opt{'within'});
		fail(2, 'within must be a duration like 30m, 12h or 2d') unless defined $within;
	}
	my $filtered = (@filter_paths || length $filter_task || @terms || defined $within) ? 1 : 0;
	if ($filtered) {
		@active = grep { list_topic_match($_, \@filter_paths, $filter_task, \@terms, $within) } @active;
		@stale  = grep { list_topic_match($_, \@filter_paths, $filter_task, \@terms, $within) } @stale;
	}
	my $verbose = $opt{'verbose'} ? 1 : 0;
	my $limit = (defined $opt{'limit'} && $opt{'limit'} =~ /^\d+$/) ? int($opt{'limit'}) : 25;
	my $shown = ($limit > 0 && @active > $limit) ? $limit : scalar @active;
	my @shown_active = @active[0 .. $shown - 1];
	my $stale_shown = ($limit > 0 && @stale > $limit) ? $limit : scalar @stale;
	my @shown_stale = @stale[0 .. $stale_shown - 1];
	my @overlaps = $verbose ? compute_overlaps(\@active) : ();
	my @worktrees = $verbose ? worktree_rows(\@active) : ();

	if ($opt{'json'}) {
		print $JSON_OUT->encode({
			dir       => $dir,
			ttl       => $ttl,
			now       => time,
			within    => $within,
			filtered  => $filtered ? JSON::PP::true : JSON::PP::false,
			claims    => ($verbose ? \@active : \@shown_active),
			stale     => ($verbose ? \@stale : (defined $within ? \@shown_stale : [])),
			worktrees => $verbose ? \@worktrees : [],
			overlaps  => $verbose ? \@overlaps : [],
		}), "\n";
		return;
	}

	if ($verbose) {
		print "claim board  $dir  (ttl " . age_text($ttl)
			. (defined $within ? ', within ' . age_text($within) : '') . ")\n";
		print "\nactive (" . scalar(@active) . "):\n";
		if (!@active) { print "  none\n" }
		for my $c (@active) {
			print '  ', $c->{'id'}, '  ', ($c->{'task'} // '?'), '  ',
				age_text($c->{'age'}), ' ago  ', claim_agent_label($c), "\n";
			print "    goal: $c->{'goal'}\n" if length($c->{'goal'} // '');
			print "    next: $c->{'next'}\n" if length($c->{'next'} // '');
			print "    note: $c->{'note'}\n" if length($c->{'note'} // '');
			print "    shared: yes (co-edit opt-in)\n" if $c->{'shared'};
			print "    exclusive: yes (no overlap until released)\n" if $c->{'exclusive'};
			my @vareas = claim_areas_of($c);
			print '    areas: ' . join(', ', @vareas) . "\n" if @vareas;
			if (defined $c->{'lease_ttl'}) {
				print '    phase: ', ($c->{'phase'} || 'working'), ' (pulse ', age_text($c->{'pulse_age'} // 0),
					' ago, lease ', age_text($c->{'lease_ttl'} // 0), ', ',
					age_text($c->{'lease_remaining'} // 0), " left)\n";
			}
			print '    paths: ', join(', ', @{ $c->{'paths'} || [] }), "\n" if @{ $c->{'paths'} || [] };
			if (defined $c->{'worktree'} && length $c->{'worktree'}) {
				my $br = length($c->{'branch'} // '') ? " [$c->{'branch'}]" : '';
				print "    worktree: $c->{'worktree'}$br\n";
			}
		}
		if (@stale) {
			print "\nstale (" . scalar(@stale) . ', prune removes these):' . "\n";
			for my $c (@stale) {
				print '  ', $c->{'id'}, '  ', ($c->{'task'} // '?'), '  ', claim_agent_label($c),
					'  - ', $c->{'stale_reason'}, "\n";
			}
		}
		print "\nworktrees (" . scalar(@worktrees) . "):\n";
		for my $w (@worktrees) {
			my $tag = $w->{'primary'} ? '*' : ' ';
			my $br  = length($w->{'branch'} // '') ? " [$w->{'branch'}]" : '';
			my $who_agent = length($w->{'name'} // '') ? $w->{'name'} : ($w->{'agent'} // '?');
			my $who = defined $w->{'claim'}
				? "  claim $w->{'claim'}  $who_agent  \"$w->{'goal'}\""
				: '  (no active claim)';
			print "  $tag ", basename($w->{'path'}), "$br$who\n";
		}
		if (@overlaps) {
			my %by = map { ($_->{'id'} // '') => $_ } @active;
			print "\noverlaps (" . scalar(@overlaps) . "):\n";
			for my $o (@overlaps) {
				my $a = $by{ $o->{'a'} } || {};
				my $b = $by{ $o->{'b'} } || {};
				my @why = (@{ $o->{'paths'} || [] }, @{ $o->{'tasks'} || [] });
				my $label = $o->{'kind'} eq 'hard' ? 'HARD  ' : $o->{'kind'} eq 'shared' ? 'SHARED' : $o->{'kind'} eq 'area' ? 'AREA  ' : $o->{'kind'} eq 'doc' ? 'DOC   ' : 'hot   ';
				print "  $label  $o->{'a'} (" . claim_agent_label($a) . ' ' . ($a->{'task'} // '?') . ")"
					. " ~ $o->{'b'} (" . claim_agent_label($b) . ' ' . ($b->{'task'} // '?') . "): "
					. join(', ', @why) . "\n";
			}
		}
		return;
	}

	# The compact default: live claims, one line each; with --within the
	# matching stale claims inside the window are listed compactly too.
	my $match = (@filter_paths || length $filter_task || @terms || defined $within) ? ' matching' : '';
	my $window = defined $within ? ' within ' . age_text($within) : '';
	print 'claim board  active (' . scalar(@active) . "$match$window)  ttl " . age_text($ttl) . "\n";
	if (!@active) {
		print "  none\n";
	}
	else {
		print compact_claim_line($_, '') . "\n" for @shown_active;
		if (@active > $shown) {
			print '  ... ' . (@active - $shown) . ' more active (narrow with topic, paths, task or within; verbose shows the full board)' . "\n";
		}
	}
	if (defined $within) {
		if (@stale) {
			print '  stale within ' . age_text($within) . ' (' . scalar(@stale) . "):\n";
			for my $c (@shown_stale) {
				print compact_claim_line($c, '  stale: ' . ($c->{'stale_reason'} // 'stale')) . "\n";
			}
			if (@stale > $stale_shown) {
				print '  ... ' . (@stale - $stale_shown) . ' more stale (narrow with topic, paths, task or within; verbose shows the full board)' . "\n";
			}
		}
	}
	elsif (@stale) {
		print '  (' . scalar(@stale) . " stale hidden; pass --verbose for the full board)\n";
	}
}

sub cmd_check {
	my ($root, $common) = @_;
	my $dir = claims_dir($common);
	my $ttl = ttl($opt{'ttl'});
	my @paths = split_paths(@{ $opt{'paths'} || [] });
	my $task = defined $opt{'task'} && length $opt{'task'} ? $opt{'task'} : undef;
	fail(2, 'check wants --paths a,b or --task slug') unless @paths || defined $task;

	# --areas, else inherit the areas this worktree's own claim declared, so a
	# check from that worktree (and agent_write's area-aware warn) sees the
	# same disjoint-area answers the claim itself got.
	my @areas = defined $opt{'areas'} ? split_areas(@{ $opt{'areas'} || [] }) : ();
	my %probe = ( id => '', task => $task // '', paths => \@paths, worktree => $root, shared => $opt{'shared'} ? 1 : 0 );
	if (!@areas) {
		my ($mine) = grep { norm_path($_->{'worktree'} // '') eq norm_path($root) && !stale_reason($_, $ttl) } read_claims($dir);
		@areas = $mine ? claim_areas_of($mine) : ();
	}
	$probe{'areas'} = \@areas if @areas;
	my (@hard, @hot, @shared, @doc, @area);
	for my $other (read_claims($dir)) {
		next if stale_reason($other, $ttl);
		my ($h, $w, $s, $t, $d, $ar) = claim_overlaps(\%probe, $other);
		push @hard, { claim => $other, paths => $h, tasks => $t } if @$h || @$t;
		push @hot,  { claim => $other, paths => $w } if @$w;
		push @shared, { claim => $other, paths => $s } if @$s;
		push @doc, { claim => $other, paths => $d } if @$d;
		push @area, { claim => $other, paths => $ar } if @$ar;
	}

	if ($opt{'json'}) {
		print $JSON_OUT->encode({
			ok        => @hard ? JSON::PP::false : JSON::PP::true,
			conflicts => \@hard,
			hot       => \@hot,
			doc       => \@doc,
			shared    => \@shared,
			area      => \@area,
		}), "\n";
		exit(@hard ? 1 : 0);
	}
	if (@hard) {
		print 'check: ' . scalar(@hard) . " active claim(s) overlap these paths\n";
		print_conflict($_, 'overlaps') for @hard;
		print_conflict($_, 'shares hot path') for @hot;
		print_conflict($_, 'shares doc path') for @doc;
		print_conflict($_, 'shares shared path') for @shared;
		print_conflict($_, 'shares disjoint area') for @area;
		if (grep { $_->{'claim'}{'shared'} } @hard) {
			print "  A holder marks its paths shared; pass --shared to co-edit if you both agree.\n";
		}
		exit 1;
	}
	print_conflict($_, 'shares hot path') for @hot;
	print_conflict($_, 'shares doc path') for @doc;
	print_conflict($_, 'shares shared path') for @shared;
	print_conflict($_, 'shares disjoint area') for @area;
	if (@shared) {
		print 'shared: co-editing ' . join(', ', map { $_->{'claim'}{'id'} } @shared) . " active claim(s)\n";
	} elsif (@doc) {
		print 'doc: prose overlap with ' . join(', ', map { $_->{'claim'}{'id'} } @doc) . " active claim(s) (reported, allowed)\n";
	} elsif (@area) {
		print 'area: same file, disjoint declared areas with ' . join(', ', map { $_->{'claim'}{'id'} } @area) . " active claim(s) (reported, allowed)\n";
	} else {
		print 'clear: no active claim on ' . join(', ', @paths) . "\n";
	}
	exit 0;
}

sub cmd_warn {
	my ($root, $common) = @_;
	my $dir = claims_dir($common);
	my $ttl = ttl($opt{'ttl'});
	my @paths = split_paths(@{ $opt{'paths'} || [] });
	fail(2, 'warn wants --paths a,b') unless @paths;
	my $wt = norm_path(defined $opt{'worktree'} && length $opt{'worktree'} ? $opt{'worktree'} : $root);
	my @areas = defined $opt{'areas'} ? split_areas(@{ $opt{'areas'} || [] }) : ();
	my %self = (
		id => '', task => '', paths => \@paths, worktree => $wt,
		shared => $opt{'shared'} ? 1 : 0,
	);
	if (!@areas) {
		my ($mine) = grep { norm_path($_->{'worktree'} // '') eq $wt && !stale_reason($_, $ttl) } read_claims($dir);
		@areas = $mine ? claim_areas_of($mine) : ();
	}
	$self{'areas'} = \@areas if @areas;
	my @warnings;
	for my $other (read_claims($dir)) {
		next if stale_reason($other, $ttl);
		next if norm_path($other->{'worktree'} // '') eq $wt;
		my ($h, $w, $s, $t, $d, $ar) = claim_overlaps(\%self, $other);
		my @why = (@$h, @$w, @$s, @$d, @$t);
		next unless @why;
		my $kind = (@$h || @$t) ? 'hard' : @$s ? 'shared' : @$d ? 'doc' : 'hot';
		my @paths_hit = (@$h, @$w, @$s, @$d);
		my @tasks_hit = @$t;
		push @warnings, {
			id => $other->{'id'} // '',
			agent => $other->{'agent'} // '',
			task => $other->{'task'} // '',
			goal => $other->{'goal'} // '',
			worktree => $other->{'worktree'} // '',
			shared => $other->{'shared'} ? 1 : 0,
			exclusive => $other->{'exclusive'} ? 1 : 0,
			areas => [ claim_areas_of($other) ],
			kind => $kind,
			paths => \@paths_hit,
			tasks => \@tasks_hit,
		};
	}
	if ($opt{'json'}) {
		print $JSON_OUT->encode({
			ok => JSON::PP::true,
			worktree => $wt,
			paths => \@paths,
			warnings => \@warnings,
		}), "\n";
		return;
	}
	if (!@warnings) {
		print 'clear: no other active claim on ' . join(', ', @paths) . "\n";
		return;
	}
	for my $w (@warnings) {
		print 'claim ', $w->{'id'}, '  ', ($w->{'agent'} || '?'), '  ', ($w->{'task'} || '?'), "\n";
		print "  goal: $w->{'goal'}\n" if defined $w->{'goal'} && length $w->{'goal'};
		my @why = (@{ $w->{'paths'} || [] }, @{ $w->{'tasks'} || [] });
		print '  why:  ' . join(', ', @why) . "\n" if @why;
		print "  shared: yes (co-edit opt-in)\n" if $w->{'shared'};
		print "  exclusive: yes (no overlap until released)\n" if $w->{'exclusive'};
		print '  areas: ' . join(', ', @{ $w->{'areas'} || [] }) . "\n" if @{ $w->{'areas'} || [] };
		print "  worktree: $w->{'worktree'}\n" if defined $w->{'worktree'} && length $w->{'worktree'};
	}
	return;
}

sub cmd_release {
	my ($root, $common) = @_;
	my $dir   = claims_dir($common);
	my $explicit_agent = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : undef;
	my $caller = defined $explicit_agent ? $explicit_agent : default_agent();
	my $by_worktree = defined $opt{'worktree'} && length $opt{'worktree'};
	my @removed;
	with_lock($dir, sub {
		my @claims = read_claims($dir);
		my @sel;
		if ($by_worktree) {
			my $wt = norm_path($opt{'worktree'});
			@sel = grep { norm_path($_->{'worktree'} // '') eq $wt } @claims;
		} elsif (defined $opt{'id'} && length $opt{'id'}) {
			my $id = pad_id($opt{'id'});
			@sel = grep { ($_->{'id'} // '') eq $id } @claims;
			fail(1, "no claim $id") unless @sel;
		} elsif (defined $opt{'task'} && length $opt{'task'}) {
			my $t = $opt{'task'};
			@sel = grep { ($_->{'task'} // '') eq $t } @claims;
		} else {
			my @in = grep { norm_path($_->{'worktree'} // '') eq norm_path($root) } @claims;
			my @own = grep { release_owner_ok($_->{'agent'} // '', $caller) } @in;
			@sel = @own ? @own : @in;
		}
		# release --worktree PATH is the system path the lander and worktree_gc
		# use and has no owner check. Any other selection removes only the
		# caller's own claim (a scoped caller also owns a bare-label claim of its
		# client); a worktree holding several claims prefers the caller's own, and
		# another agent's claim needs --force.
		if (!$by_worktree && @sel && !$opt{'force'}) {
			my @foreign = grep {
				!release_owner_ok($_->{'agent'} // '', $caller)
					|| (norm_path($_->{'worktree'} // '') ne norm_path($root) && !$explicit_agent)
			} @sel;
			if (@foreign) {
				my @owners = grep { defined && length } map { $_->{'agent'} // '' } @foreign;
				my $hint = (@foreign == 1 && @owners == 1)
					? "pass --agent $owners[0] to release it as its owner, or --force to remove another agent's claim"
					: 'pass --force to remove';
				fail(1, 'claim ' . join(', ', map {
					($_->{'id'} // '?') . ' by ' . ($_->{'agent'} // '?')
				} @foreign) . ' belongs to another agent or worktree; ' . $hint);
			}
		}
		for my $c (@sel) {
			unlink "$dir/$c->{'id'}.json";
			push @removed, $c;
		}
	});
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ released => [ map { $_->{'id'} } @removed ] }), "\n";
		return;
	}
	if (!@removed) {
		print 'no claim for ' . ($by_worktree ? norm_path($opt{'worktree'}) : $root) . "\n";
		return;
	}
	for my $c (@removed) {
		print 'released ', $c->{'id'}, '  ', ($c->{'task'} // '?'), '  ', ($c->{'agent'} // '?'), "\n";
	}
}

sub cmd_adopt {
	my ($root, $common) = @_;
	my $dir   = claims_dir($common);
	my $explicit_agent = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : undef;
	my $caller = defined $explicit_agent ? $explicit_agent : default_agent();
	my $by_worktree = defined $opt{'worktree'} && length $opt{'worktree'};
	my $reason = defined $opt{'note'} ? $opt{'note'} : '';
	my $job_override = defined $opt{'job'} && length $opt{'job'} ? pad_id($opt{'job'}) : undef;
	my @adopted;
	with_lock($dir, sub {
		my @claims = read_claims($dir);
		my @sel;
		if ($by_worktree) {
			my $wt = norm_path($opt{'worktree'});
			@sel = grep { norm_path($_->{'worktree'} // '') eq $wt } @claims;
		} elsif (defined $opt{'id'} && length $opt{'id'}) {
			my $id = pad_id($opt{'id'});
			@sel = grep { ($_->{'id'} // '') eq $id } @claims;
			fail(1, "no claim $id") unless @sel;
		} elsif (defined $opt{'task'} && length $opt{'task'}) {
			my $t = $opt{'task'};
			@sel = grep { ($_->{'task'} // '') eq $t } @claims;
		} else {
			my @in = grep { norm_path($_->{'worktree'} // '') eq norm_path($root) } @claims;
			my @own = grep { release_owner_ok($_->{'agent'} // '', $caller) } @in;
			@sel = @own ? @own : @in;
		}
		if (@sel > 1) {
			my @mine = grep { same_claim_owner($_->{'agent'} // '', $caller) } @sel;
			@sel = @mine if @mine;
		}
		if (@sel > 1) {
			fail(1, 'multiple claims match (' . join(', ', map { $_->{'id'} } @sel) . '); pass --id N to adopt one');
		}
		my $c = $sel[0];
		return unless $c;
		my $old_agent = $c->{'agent'} // '';
		my $is_own = length $old_agent && release_owner_ok($old_agent, $caller);
		if (!$is_own && !$opt{'force'}) {
			fail(1, 'claim ' . ($c->{'id'} // '?') . ' by ' . ($old_agent || '?')
				. ' belongs to another agent; pass --force to adopt/take it over');
		}
		my $now = time;
		my $wt_path = $c->{'worktree'} // '';
		my $lease_expired = (defined $c->{'pulse'} && defined $c->{'lease_ttl'}
			&& ($c->{'pulse'} + $c->{'lease_ttl'}) < $now) ? 1 : 0;
		my $wt_missing = (length $wt_path && !-d $wt_path) ? 1 : 0;
		my $stale = ($lease_expired || $wt_missing) ? 1 : 0;
		$c->{'history'} = [] unless ref $c->{'history'} eq 'ARRAY';
		push @{$c->{'history'}}, {
			at => $now, action => 'adopt', from => $old_agent, to => $caller,
			force => $opt{'force'} ? 1 : 0, stale => $stale,
			lease_expired => $lease_expired, worktree_missing => $wt_missing,
			reason => $reason, job_id => $job_override // $c->{'job_id'},
		};
		$c->{'adopted_from'} = $old_agent if length $old_agent;
		$c->{'adopted_at'} = $now;
		$c->{'agent'} = $caller;
		$c->{'pulse'} = $now;
		$c->{'updated'} = $now;
		$c->{'phase_since'} = $now;
		$c->{'phase'} = 'working';
		$c->{'lease_ttl'} = 3600 unless defined $c->{'lease_ttl'} && length $c->{'lease_ttl'};
		$c->{'pulse_count'} = ($c->{'pulse_count'} // 0) + 1;
		$c->{'last_pulse_tool'} = 'adopt';
		write_claim($dir, $c);
		my $notified = 0;
		if (length $old_agent && !same_claim_owner($old_agent, $caller)) {
			my $msg = eval { _write_note($root, $dir, $caller, $old_agent,
				'Claim ' . ($c->{'id'} // '?') . ' (' . ($c->{'task'} // '?') . ') adopted by ' . $caller
				. ($stale ? ' (stale/abandoned' . ($wt_missing ? ', worktree gone' : ', lease expired') . ')' : '')
				. ($reason ne '' ? ': ' . $reason : '.')
				. ' Paths, goal, job and lease transferred; adoption recorded.',
				'normal', '', undef, 0); };
			$notified = (ref $msg eq 'HASH' && defined $msg->{'id'}) ? 1 : 0;
		}
		my $jid = $job_override;
		if (!defined $jid && defined $c->{'job_id'} && length $c->{'job_id'}) {
			$jid = pad_id($c->{'job_id'});
		}
		my ($job_code, $job_data, $job_warning);
		if (defined $jid && length $jid) {
			my $jobs_script = "$root/scripts/agent_jobs.pl";
			if (-f $jobs_script) {
				my $jcwd = (length $wt_path && -d $wt_path) ? $wt_path : $root;
				my @targv = ('take', '--id', $jid, '--claim', $c->{'id'}, '--agent', $caller, '--force', '--json');
				($job_code, $job_data) = run_jobs_json($jcwd, $jobs_script, @targv);
				if ($job_code != 0 || ref $job_data ne 'HASH' || !$job_data->{'ok'}) {
					$job_warning = "claim adopted but job $jid relink failed (exit $job_code); run: agent_jobs.pl take --id $jid --claim $c->{'id'} --agent $caller --force";
				}
			} else {
				$job_warning = "claim adopted but agent_jobs.pl missing; job $jid not relinked";
			}
		}
		push @adopted, { id => $c->{'id'}, task => $c->{'task'}, from => $old_agent, agent => $caller,
			job_id => $jid, notified => $notified, stale => $stale, job_warning => $job_warning };
	});
	for my $a (@adopted) {
		if ($opt{'json'}) {
			print $JSON_OUT->encode({ ok => 1, adopted => $a->{'id'}, task => $a->{'task'},
				from => $a->{'from'}, agent => $a->{'agent'}, job_id => $a->{'job_id'},
				notified => $a->{'notified'}, stale => $a->{'stale'}, job_warning => $a->{'job_warning'} }), chr(10);
		} else {
			print 'adopted ', $a->{'id'}, '  ', ($a->{'task'} // '?'), '  ', ($a->{'from'} || '?'), ' -> ', $a->{'agent'}, chr(10);
			print '  job ', $a->{'job_id'}, ' relinked;', chr(10) if defined $a->{'job_id'} && length $a->{'job_id'};
			print 'old holder notified;', chr(10) if $a->{'notified'};
			print '  (stale/abandoned)', chr(10) if $a->{'stale'};
			print '  WARNING: ', $a->{'job_warning'}, chr(10) if defined $a->{'job_warning'} && length $a->{'job_warning'};
		}
	}
	fail(1, 'no claim to adopt for ' . ($by_worktree ? norm_path($opt{'worktree'}) : $root)) unless @adopted;
}

sub cmd_message {
	my ($root, $common) = @_;
	my $dir   = claims_dir($common);
	my $agent = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : default_agent();
	my $to = defined $opt{'to'} ? $opt{'to'} : '';
	$to =~ s/^\s+|\s+$//g;
	my $text = defined $opt{'text'} ? $opt{'text'} : '';
	my $priority = defined $opt{'priority'} && length $opt{'priority'} ? lc $opt{'priority'} : 'normal';
	$priority =~ s/^\s+|\s+$//g;
	fail(2, 'priority must be normal, high or emergency')
		unless $priority eq 'normal' || $priority eq 'high' || $priority eq 'emergency';
	my $status = defined $opt{'status'} && length $opt{'status'} ? lc $opt{'status'} : '';
	$status =~ s/^\s+|\s+$//g;
	my $msg = _write_note($root, $dir, $agent, $to, $text, $priority, $status,
		$opt{'reply-to'}, $opt{'reply-all'});
	_print_note($msg);
}

# One written note: the shared path for `message` and `reply`. Resolves claim
# targets under the board lock, links reply_to/thread, normalises the reply
# status, writes the file and pushes the realtime websocket frame. Returns the
# stored message hash.
sub _write_note {
	my ($root, $dir, $agent, $to, $text, $priority, $status, $reply_to, $reply_all) = @_;
	$to = '' unless defined $to && !ref $to;
	$to =~ s/^\s+|\s+$//g;
	$text = '' unless defined $text && !ref $text;
	$priority = 'normal' unless defined $priority && length $priority;
	my $reply_id = '';
	if (defined $reply_to && !ref $reply_to && length "$reply_to") {
		$reply_id = lc "$reply_to";
		$reply_id =~ s/^\s+|\s+$//g;
		$reply_id =~ s/^#//;
		$reply_id = pad_id($reply_id);
	}
	my $st = '';
	if (defined $status && !ref $status && length "$status") {
		$st = claim_messages_ready() && defined &subs::claim_message_reply_status
			? &subs::claim_message_reply_status($status) : _msg_status($status);
		fail(2, 'status must be ack, affirm or dismiss') unless length $st;
	}
	my $stored;
	with_lock($dir, sub {
		my $parent = length $reply_id ? read_message_by_id($dir, $reply_id) : undef;
		if (length $reply_id && !$parent) {
			# A parent may be in the board's messages dir reached another way
			# (team message, padded/unpadded id): try the padded form too.
			my $pad = pad_id($reply_id);
			$parent = $pad ne $reply_id ? read_message_by_id($dir, $pad) : undef;
			$reply_id = $pad if $parent && length $pad;
		}
		if (defined $reply_all && $reply_all) {
			fail(2, 'reply-all wants --reply-to <message id>') unless length $reply_id && $parent;
			my $list = claim_messages_ready() && defined &subs::claim_message_reply_recipients
				? &subs::claim_message_reply_recipients($parent, $agent)
				: _msg_reply_recipients($parent, $agent);
			$to = @$list ? join(',', @$list) : ($parent->{'from'} // '');
		}
		if ($priority eq 'emergency' && !length $to) { $to = 'all'; }
		fail(2, 'message wants --to <claim-id|task|agent>') unless length $to;
		fail(2, 'message wants --text "the change"') unless length $text;
		my $ttl = ttl($opt{'ttl'});
		my @claims = grep { !stale_reason($_, $ttl) } read_claims($dir);
		my @targets;
		for my $t (split /,/, $to) {
			my $one = $t;
			$one =~ s/^\s+|\s+$//g;
			next unless length $one;
			push @targets, grep {
				($_->{'id'} // '') eq pad_id($one)
					|| ($_->{'id'} // '') eq $one
					|| ($_->{'task'} // '') eq $one
					|| ($_->{'agent'} // '') eq $one
			} @claims;
		}
		my %seen_t = map { ($_->{'id'} // '') => $_ } @targets;
		@targets = values %seen_t;
		my $common_dir = $dir;
		$common_dir =~ s{/agent-claims$}{};
		my @to_agent_ids = map { $_->{'agent'} // '' } grep { defined $_->{'agent'} && length $_->{'agent'} } @targets;
		my %seen_a = map { $_ => 1 } @to_agent_ids;
		if (agent_names_ready()) {
			for my $t (split /,/, $to) {
				my $one = $t;
				$one =~ s/^\s+|\s+$//g;
				next unless length $one;
				next if $one =~ /^\d+$/;
				my $res = eval { subs::agent_name_resolve($common_dir, $one) };
				next unless defined $res && length $res;
				push @to_agent_ids, $res unless $seen_a{$res}++;
			}
		}
		my $id = next_message_id($dir);
		my $now = time;
		my $warranty;
		if ($opt{'no_warranty'}) {
			$warranty = 0;
		}
		else {
			my $given = defined $opt{'warranty'} && length $opt{'warranty'} ? $opt{'warranty'} : undef;
			fail(2, 'warranty must be a non-negative number of seconds')
				unless !defined $given || $given =~ /^\d+$/;
			$warranty = claim_messages_ready() && defined &subs::claim_message_warranty_at
				? &subs::claim_message_warranty_at($now, $given)
				: (defined $given ? ($given > 0 ? $now + int($given) : 0) : $now + 14 * 86400);
		}
		my %m = (
			id       => $id,
			from     => $agent,
			to       => $to,
			text     => $text,
			priority => $priority,
			time     => $now,
			warranty => $warranty,
			worktree => $root,
			branch   => current_branch(),
		);
		if (length $reply_id) {
			$m{'reply_to'} = $reply_id;
			my $thread = $parent ? (claim_messages_ready() && defined &subs::claim_message_thread_of
				? &subs::claim_message_thread_of($parent) : _msg_thread_of($parent)) : '';
			$m{'thread'} = length $thread ? $thread : $reply_id;
			$m{'type'} = 'reply';
		}
		if (length $st) {
			$m{'status'} = $st;
			$m{'type'} = 'reply' unless defined $m{'type'};
		}
		$m{'to_claims'} = [ map { $_->{'id'} } @targets ] if @targets;
		$m{'to_agents'} = \@to_agent_ids if @to_agent_ids;
		# `--to me` (or owner, you, or the Me → My name spelling) addresses the
		# person; mark it so the board's personal chat log and notification
		# tick pick it up.
		if (claim_messages_ready() && defined &subs::claim_message_person_target) {
			my $pname = &subs::claim_message_person_name($common_dir);
			$m{'person'} = 1 if &subs::claim_message_person_target($to, $pname);
		}
		elsif ($to =~ /^\s*(?:me|owner|you)\s*$/i) {
			$m{'person'} = 1;
		}
		write_message($dir, \%m);
		$stored = \%m;
	});
	_push_note($common, $stored);
	return $stored;
}

sub _push_note {
	my ($common, $m) = @_;
	return 0 unless ref $m eq 'HASH';
	return 0 unless claim_messages_ready() && defined &subs::claim_message_push;
	my $frame = {
		agent_message => {
			id => ($m->{'id'} // ''),
			from => ($m->{'from'} // ''),
			to => ($m->{'to'} // ''),
			type => ($m->{'type'} // ''),
			priority => ($m->{'priority'} // 'normal'),
			status => ($m->{'status'} // ''),
			reply_to => ($m->{'reply_to'} // ''),
			thread => ($m->{'thread'} // ''),
			text => substr(($m->{'text'} // ''), 0, 160),
			time => ($m->{'time'} // time()),
		},
		agent_claims => 'changed',
	};
	my $ok = eval { &subs::claim_message_push($common, '', $frame) ? 1 : 0 };
	return $ok ? 1 : 0;
}

sub _print_note {
	my ($msg) = @_;
	return unless ref $msg eq 'HASH';
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, message => $msg }), "\n";
		return;
	}
	print 'message ', $msg->{'id'}, '  ', $msg->{'from'}, ' -> ', $msg->{'to'}, "\n";
	print '  priority: ', $msg->{'priority'}, (($msg->{'priority'} // '') eq 'emergency' ? ' (broadcast to all)' : ''), "\n"
		if ($msg->{'priority'} // 'normal') ne 'normal';
	print '  status: ', $msg->{'status'}, "\n" if defined $msg->{'status'} && length $msg->{'status'};
	print '  reply to: ', $msg->{'reply_to'}, "\n" if defined $msg->{'reply_to'} && length $msg->{'reply_to'};
	print '  text: ', $msg->{'text'}, "\n";
}

sub cmd_show {
	my ($root, $common) = @_;
	my $dir = claims_dir($common);
	my $raw = defined $opt{'id'} ? $opt{'id'} : '';
	$raw =~ s/^\s+|\s+$//g;
	$raw =~ s/^#//;
	fail(2, 'show wants --id <message id>') unless length $raw;
	my $id = pad_id($raw);
	my $m = read_message_by_id($dir, $id) || read_message_by_id($dir, $raw);
	fail(1, "no message $id") unless $m;
	if ($opt{'json'}) {
		print $JSON_OUT->encode({ ok => JSON::PP::true, message => $m }), "\n";
		return;
	}
	_print_note($m);
	print '  warranty: ', $m->{'warranty'}, "\n"
		if defined $m->{'warranty'} && !ref $m->{'warranty'} && $m->{'warranty'} =~ /^\d+$/ && $m->{'warranty'} > 0;
}

sub cmd_reply {
	my ($root, $common) = @_;
	my $dir   = claims_dir($common);
	my $agent = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : default_agent();
	my $text = defined $opt{'text'} ? $opt{'text'} : '';
	my $reply_id = defined $opt{'reply-to'} && length $opt{'reply-to'} ? $opt{'reply-to'}
		: (defined $opt{'id'} && length $opt{'id'} ? $opt{'id'} : '');
	fail(2, 'reply wants --id <message id> (or --reply-to)') unless length $reply_id;
	fail(2, 'reply wants --text "..."') unless length $text;
	my $priority = defined $opt{'priority'} && length $opt{'priority'} ? lc $opt{'priority'} : 'normal';
	$priority =~ s/^\s+|\s+$//g;
	fail(2, 'priority must be normal, high or emergency')
		unless $priority eq 'normal' || $priority eq 'high' || $priority eq 'emergency';
	my $status = defined $opt{'status'} && length $opt{'status'} ? $opt{'status'} : '';
	my $to = defined $opt{'to'} ? $opt{'to'} : '';
	$to =~ s/^\s+|\s+$//g;
	my $reply_all = $opt{'reply-all'} || $opt{'all'};
	my $clean = lc $reply_id;
	$clean =~ s/^\s+|\s+$//g;
	$clean =~ s/^#//;
	$clean = pad_id($clean);
	# Find the parent: the messages store holds claim notes; a team message
	# might live in the same dir (AgentTeams reuses it), so the same lookup works.
	my $parent = read_message_by_id($dir, $clean);
	if (!$parent) { fail(1, "no message $clean to reply to"); }
	if (!$reply_all && !length $to) {
		my $from = $parent->{'from'} // '';
		$to = $from if defined $from && length $from;
	}
	my $msg = _write_note($root, $dir, $agent, $to, $text, $priority, $status, $clean, $reply_all);
	_print_note($msg);
}

sub inbox_matches {
	my ($m, $agent, $mine_ids, $mine_tasks) = @_;
	return 1 if ($m->{'priority'} // '') eq 'emergency';
	my $to = $m->{'to'} // '';
	my $am = claim_messages_ready() && defined &subs::claim_message_agent_match
		? \&subs::claim_message_agent_match : \&_msg_agent_match;
	return 1 if $am->($to, $agent);
	for my $t (split /,/, $to) {
		return 1 if $am->($t, $agent);
	}
	return 1 if $mine_ids->{$to};
	return 1 if $mine_tasks->{$to};
	for my $id (@{ $m->{'to_claims'} || [] }) {
		return 1 if $mine_ids->{$id} || $mine_ids->{pad_id($id)};
	}
	for my $a (@{ $m->{'to_agents'} || [] }) {
		return 1 if $am->($a, $agent);
	}
	return 0;
}

sub cmd_inbox {
	my ($root, $common) = @_;
	my $dir   = claims_dir($common);
	my $agent = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : default_agent();
	my @claims = read_claims($dir);
	my (%mine_ids, %mine_tasks);
	for my $c (@claims) {
		my $same_worktree = norm_path($c->{'worktree'} // '') eq norm_path($root);
		my $same_agent = ($c->{'agent'} // '') eq $agent;
		next unless $same_worktree || $same_agent;
		if (defined $c->{'id'} && length $c->{'id'}) {
			$mine_ids{$c->{'id'}} = 1;
			$mine_ids{pad_id($c->{'id'})} = 1;
		}
		$mine_tasks{$c->{'task'}} = 1 if defined $c->{'task'} && length $c->{'task'};
	}
	my @messages = sort {
		($b->{'time'} // 0) <=> ($a->{'time'} // 0) || ($b->{'id'} // '') cmp ($a->{'id'} // '')
	} read_messages($dir);
	my @selected = $opt{'all'}
		? @messages
		: grep { inbox_matches($_, $agent, \%mine_ids, \%mine_tasks) } @messages;
	my $total = scalar @selected;
	my $limit;
	if (defined $opt{'limit'} && length $opt{'limit'}) {
		fail(2, 'limit must be a number of messages (0 means no cap)') unless $opt{'limit'} =~ /^\d+$/;
		$limit = int($opt{'limit'});
	}
	elsif ($opt{'all'}) {
		$limit = 0;
	}
	else {
		$limit = 10;
	}
	@selected = @selected[0 .. $limit - 1] if $limit > 0 && @selected > $limit;
	if ($opt{'json'}) {
		print $JSON_OUT->encode({
			agent    => $agent,
			total    => $total,
			messages => \@selected,
		}), "\n";
		return;
	}
	if (!@selected) {
		print "inbox: no messages for $agent\n";
		return;
	}
	for my $m (@selected) {
		my $age = age_text(time - ($m->{'time'} // time));
		my $prio = $m->{'priority'} // 'normal';
		my $tag = $prio eq 'emergency' ? '[emergency] ' : ($prio eq 'high' ? '[high] ' : '');
		my $st = defined $m->{'status'} && length $m->{'status'} ? "[$m->{'status'}] " : '';
		my $rt = defined $m->{'reply_to'} && length $m->{'reply_to'} ? " (reply to #$m->{'reply_to'})" : '';
		print $m->{'id'}, '  ', $tag, $st, $age, ' ago  ', ($m->{'from'} // '?'), ' -> ', ($m->{'to'} // '?'), "$rt\n";
		print '  ', ($m->{'text'} // ''), "\n";
	}
	if (@selected < $total) {
		print '  ... ', ($total - scalar @selected), " older hidden (use --limit N or --all)\n";
	}
}

sub cmd_pulse {
	my ($root, $common) = @_;
	my $dir = claims_dir($common);
	my $phase = defined $opt{'phase'} && length $opt{'phase'} ? $opt{'phase'} : undef;
	if (defined $phase && !pulse_phase_ok($phase)) {
		fail(2, 'phase must be working, landing, blocked or review');
	}
	if (defined $opt{'lease'} && $opt{'lease'} !~ /^\d+$/) {
		fail(2, 'lease must be a number of seconds');
	}
	my $by_id = defined $opt{'id'} && length $opt{'id'};
	my $by_wt = defined $opt{'worktree'} && length $opt{'worktree'};
	my $agent = defined $opt{'agent'} && length $opt{'agent'} ? $opt{'agent'} : undef;
	my $wt = $by_wt ? norm_path($opt{'worktree'}) : ($by_id ? '' : norm_path($root));
	my $id = $by_id ? pad_id($opt{'id'}) : '';
	my @touched;
	with_lock($dir, sub {
		my @claims = read_claims($dir);
		my @sel;
		if ($by_id) {
			@sel = grep { ($_->{'id'} // '') eq $id } @claims;
			fail(1, "no claim $id") unless @sel;
		}
		elsif ($by_wt) {
			@sel = grep { norm_path($_->{'worktree'} // '') eq $wt } @claims;
		}
		elsif (length $wt) {
			@sel = grep { norm_path($_->{'worktree'} // '') eq $wt } @claims;
		}
		if (defined $agent && length $agent) {
			my @mine = grep { same_claim_owner($_->{'agent'} // '', $agent) } @sel;
			if (!$by_id && !$by_wt && @sel && !@mine && !$opt{'force'}) {
				fail(1, 'this worktree is claimed by ' . ($sel[0]->{'agent'} // '?')
					. ' (' . ($sel[0]->{'id'} // '?') . '); pass --force or --id');
			}
			@sel = @mine if @mine || ($by_id || $by_wt);
		}
		fail(1, 'no matching claim to pulse') unless @sel;
		my $now = time;
		for my $c (@sel) {
			my $old_phase = claim_pulse_phase($c);
			my $p = defined $phase ? $phase : $old_phase;
			my $lease = (defined $opt{'lease'} && $opt{'lease'} > 0) ? int($opt{'lease'}) : pulse_lease_default($p);
			my $old_agent = $c->{'agent'} // '';
			my $upgraded = (defined $agent && length $agent
				&& claim_agent_base($agent) ne $agent
				&& claim_agent_base($old_agent) eq $old_agent
				&& same_claim_owner($old_agent, $agent)) ? 1 : 0;
			$c->{'phase'} = $p;
			$c->{'lease_ttl'} = $lease;
			$c->{'agent'} = $agent if $upgraded;
			$c->{'pulse'} = $now;
			$c->{'pulse_count'} = (($c->{'pulse_count'} // 0) + 1);
			$c->{'last_pulse_tool'} = $opt{'tool'} if defined $opt{'tool'} && length $opt{'tool'};
			if ($old_phase ne $p || $upgraded) {
				$c->{'updated'} = $now;
				$c->{'phase_since'} = $now;
				$c->{'phase_changed'} = $now if $old_phase ne $p;
			}
			$c->{'phase_since'} = $now if !defined $c->{'phase_since'};
			for my $field (qw(next note ticket)) {
				next unless defined $opt{$field};
				$c->{$field} = $opt{$field};
				$c->{'updated'} = $now;
			}
			write_claim($dir, $c);
			push @touched, $c;
		}
	});
	if ($opt{'json'}) {
		print $JSON_OUT->encode({
			ok => JSON::PP::true,
			claims => \@touched,
		}), "\n";
		return;
	}
	for my $c (@touched) {
		print 'pulsed ', ($c->{'id'} // '?'), '  ', ($c->{'task'} // '?'), '  ', ($c->{'agent'} // '?'),
			'  phase ', claim_pulse_phase($c), ' (lease ', age_text(claim_pulse_lease($c, claim_pulse_phase($c))), ")\n";
	}
}

# Put the unfinished job slice a stale claim held back to open so the next
# agent can take it. A done job is landed and left alone, and a job carrying
# completion stamps (finished, but its status never flipped to done) is
# marked done here instead of being reopened: reopening it is how a leader
# later hands a completed job out again. Caller holds the board lock.
sub reopen_claim_job {
	my ($common, $c, $now) = @_;
	return () unless defined $common && length $common && ref $c eq 'HASH';
	my $cid = pad_id($c->{'id'} // '');
	my $jid = pad_id($c->{'job_id'} // '');
	return () unless length $cid || length $jid;
	my $jdir = "$common/$DIR_NAME/jobs";
	opendir(my $dh, $jdir) or return ();
	my @names = sort grep { /^\d+\.json$/ } readdir($dh);
	closedir $dh;
	my @reopened;
	for my $name (@names) {
		my $path = "$jdir/$name";
		open(my $fh, '<', $path) or next;
		local $/;
		my $text = <$fh>;
		close $fh;
		my $job = eval { $JSON_ONE->decode($text // '') };
		next unless ref $job eq 'HASH';
		my $st = lc($job->{'status'} // 'open');
		next unless $st =~ /^(?:claimed|planning|building|testing)$/;
		my $jcid = pad_id($job->{'claim_id'} // '');
		my $job_id = pad_id($job->{'id'} // ($name =~ /^(\d+)/ ? $1 : ''));
		my $links = (length $jcid && length $cid && $jcid eq $cid)
			|| (length $jid && length $job_id && $jid eq $job_id
				&& (!length $jcid || $jcid eq $cid));
		next unless $links;
		my $completed = length($job->{'completed_at'} // '') || length($job->{'completed_by'} // '')
			|| length($job->{'completed_claim_id'} // '');
		if (!$completed) {
			$job->{'status'} = 'open';
			delete @{$job}{qw(claimed_by claimed_at claim_id worktree branch completed_by completed_at completed_claim_id auto_closed_by_job)};
		}
		else {
			$job->{'status'} = 'done';
		}
		$job->{'updated_at'} = $now;
		if (!$completed) {
			$job->{'reopened_at'} = $now;
			$job->{'reopened_from_claim'} = $cid if length $cid;
		}
		$job->{'id'} = $job_id if length $job_id;
		my $tmp = "$path.$$.tmp";
		open(my $wfh, '>', $tmp) or next;
		print $wfh $JSON->encode($job);
		close($wfh) or do { unlink $tmp; next };
		unless (rename($tmp, $path)) { unlink $tmp; next }
		push @reopened, { id => $job_id, title => ($job->{'title'} // '') } unless $completed;
	}
	return @reopened;
}

sub cmd_prune {
	my ($root, $common) = @_;
	my $dir = claims_dir($common);
	my $ttl = ttl($opt{'ttl'});
	my @removed;
	with_lock($dir, sub {
		for my $c (read_claims($dir)) {
			my $r = stale_reason($c, $ttl);
			next unless $r;
			unlink "$dir/$c->{'id'}.json";
			$c->{'stale_reason'} = $r;
			my @reopened = reopen_claim_job($common, $c, time);
			$c->{'reopened_jobs'} = [ map { $_->{'id'} } @reopened ] if @reopened;
			push @removed, $c;
		}
	});
	if ($opt{'json'}) {
		print $JSON_OUT->encode({
			pruned => [ map { { id => $_->{'id'}, reason => $_->{'stale_reason'},
				(@{ $_->{'reopened_jobs'} || [] } ? (reopened_jobs => $_->{'reopened_jobs'}) : ()) } } @removed ],
		}), "\n";
		return;
	}
	if (!@removed) {
		print "nothing stale\n";
		return;
	}
	for my $c (@removed) {
		print 'pruned ', $c->{'id'}, '  ', ($c->{'task'} // '?'), '  ', ($c->{'agent'} // '?'),
			'  - ', $c->{'stale_reason'}, "\n";
	}
	print 'pruned ' . scalar(@removed) . " stale claim(s)\n";
}
