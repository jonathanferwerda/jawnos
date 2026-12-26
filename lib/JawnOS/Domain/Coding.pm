package subs;

# The Coding agent's background run.
#
# A run used to be one blocking request: the browser held the connection while
# the model, the tools and the git routine ran, so a reload, a tree restart or
# the agent's own "restart" step killed the answer it had already earned. It is
# a Minion job now, on its own `coding` queue, and perl/Coding.pl consumes that
# queue from a process the master starts and leaves alone across a tree restart.
#
# The job row is Minion's; the run the panel watches is a per-device setting
# (`coding_run_<id>`), written after every step. That is what lets a re-opened
# page reattach to a run that is still going, and read the finished one without
# the browser having been present for it.
#
# The heavy lifting stays where it was: Manager::coding_execute (the checked
# toolset), Manager::coding_system_prompt (the prompt plus AGENTS.md) and
# Manager::coding_conversation_*. The worker boots the app before it runs a
# job, so those helpers are there; a test that only exercises the job record
# does not need them.
use strict;
use warnings;
use utf8;

use Mojo::JSON qw(decode_json encode_json);
use Minion;
use MIME::Base64 ();
use File::Temp ();
use File::Path ();
use Digest::SHA ();
use POSIX ();
use Cwd ();
use IO::Handle ();
use Time::HiRes ();
use JawnOS::Platform::Process ();

# The coding queue is its own SQLite file, not the tree's minion.db. The master
# wipes ~/.president on a reload (that is how the tree gets a clean run state),
# and a queued coding run must not be part of what that clears. Both the web
# process (enqueue, poll) and perl/Coding.pl (consume) open this one.
our $coding_minion;

sub coding_minion {
	unless ($coding_minion) {
		my $dir = &subs::home('~/.president');
		$coding_minion = Minion->new(SQLite => $dir . '/coding-queue.db');
		$coding_minion->add_task(coding_run => \&coding_run_job);
	}
	return $coding_minion;
}

# How much of a tool's answer the panel keeps. The model still sees all of it;
# this is the step list a person reads, so a 40 KB file dump is trimmed here.
our $coding_step_view_bytes = 1200;

# How much of the model's reasoning the panel keeps beside a step.
our $coding_reasoning_view_bytes = 4000;

# The number of model turns one run gets. A full fix, scoped test and landing
# needs more than the old request's twelve; the Plat coding rows can choose any
# number in the clamped range below.
our $coding_run_turns = 60;

# The configured turn budget: Configure -> Plat -> Coding -> Turns per run. A
# missing, empty or non-numeric value uses the default, and the low/high ends are
# clamped so a typo cannot make a run tiny or unbounded.
sub coding_run_turn_max {
	my $n = &subs::setting_grabber({ app => 'mail', setting => 'coding_turns' });
	return $coding_run_turns unless defined $n && "$n" =~ /^\d+$/;
	$n = $n + 0;
	return 8 if $n < 8;
	# The high end is 300: a run that has not written anything by then is
	# surveying, and a larger budget only pays for more of the same.
	return 300 if $n > 300;
	return $n;
}

# The instruction beside the history names the turn and its budget. A model
# cannot manage a budget it cannot see: past the halfway mark it is told to
# write with what it has and finish, rather than survey the tree for another
# turn. Pure, so the wording is tested without a run.
sub coding_turn_note {
	my ($turn, $turn_max) = @_;
	$turn = (defined $turn && "$turn" =~ /^\d+$/) ? $turn + 0 : 0;
	$turn_max = (defined $turn_max && "$turn_max" =~ /^\d+$/) ? $turn_max + 0 : 0;
	return '' unless $turn > 0 && $turn_max > 0;
	my $note = "Turn $turn of $turn_max.";
	if ($turn * 2 > $turn_max) {
		$note .= " You are past half the turn budget: write what you have now"
			. " (patch, test, bump, commit, land). Do not survey further; if"
			. " something is still missing, say what it is and stop.";
	}
	return $note;
}

# The survey budget for a write task: turns that only read do not change the
# tree, so a model can survey forever without doing the work. After this many
# read-only turns the instruction says to stop and write; at the hard limit a
# read-only reply is refused. A write, patch, bump or commit resets it, so the
# agent can survey again to check a change it made.
our $coding_survey_soft = 6;
our $coding_survey_hard = 12;

sub coding_survey_note {
	my ($read_turns, $soft, $hard) = @_;
	$read_turns = (defined $read_turns && "$read_turns" =~ /^\d+$/) ? $read_turns + 0 : 0;
	$soft = (defined $soft && "$soft" =~ /^\d+$/) ? $soft + 0 : $coding_survey_soft;
	$soft = 0 if $soft < 0;
	$hard = (defined $hard && "$hard" =~ /^\d+$/) ? $hard + 0 : $coding_survey_hard;
	$hard = $soft + 1 if $hard <= $soft;
	return '' if $read_turns < $soft;
	if ($read_turns >= $hard) {
		return "Survey budget spent: $read_turns turns without a write. Read-only"
			. " replies (a batch, a terminal survey, a read) are refused now;"
			. " write or patch with what you have, or answer done and say what"
			. " is still missing.";
	}
	return "You have spent $read_turns turns reading without writing. Stop the"
		. " broad survey: at most one more targeted read (a terminal survey"
		. " counts as a read), then write or patch with what you have.";
}

# The survey budget for one conversation: its own soft/hard settings first,
# then the mail app's, then 6/12. Clamped so a typo cannot fail every write
# task at once or let a run survey without bound. Any failure is the default.
sub coding_survey_limits {
	my ($conversation) = @_;
	my ($soft, $hard) = (6, 12);
	my $ok = eval {
		my $name = &coding_conversation_key($conversation);
		my $pick = sub {
			my ($per_conv, $mail_name) = @_;
			my $clean = sub {
				my ($v) = @_;
				return undef if !defined $v || ref $v;
				$v = "$v";
				$v =~ s/^\s+|\s+$//g;
				return $v =~ /^\d+$/ ? $v + 0 : undef;
			};
			my $v = $clean->(&coding_conv_setting($per_conv, $name));
			$v = $clean->(&subs::setting_grabber({ app => 'mail', setting => $mail_name }))
				unless defined $v;
			return $v;
		};
		my $soft_v = $pick->('coding_survey_soft_', 'coding_survey_soft');
		my $hard_v = $pick->('coding_survey_hard_', 'coding_survey_hard');
		$soft = defined $soft_v ? $soft_v : 6;
		$hard = defined $hard_v ? $hard_v : 12;
		$soft = 0 if $soft < 0;
		$soft = 30 if $soft > 30;
		$hard = $soft + 1 if $hard <= $soft;
		$hard = 60 if $hard > 60;
		1;
	};
	return (6, 12) unless $ok;
	return ($soft, $hard);
}

# Whether a shell command only looks around, rather than running a check or
# changing something. A write/check token wins over a read token: `cat x`
# surveys, `cargo test` and `make x >log` do not, and neither is refused or
# counted as a read by the survey budget. Pure.
sub coding_terminal_read_only {
	my ($command) = @_;
	return 0 if !defined $command || ref $command;
	my $cmd = "$command";
	return 0 unless length $cmd;
	return 0 if $cmd =~ /\b(?:test|prove|make|cargo|gradle|pio|build|commit|land|patch|bump|mv|cp|rm|chmod|tee)\b/;
	return 0 if index($cmd, '>') >= 0;
	return 0 if $cmd =~ /\bsed\s+-\w*i\w*(?:\s|$)/;
	return 0 if $cmd =~ m{scripts/run_tests} || $cmd =~ /\brun_tests\b/;
	return 0 if $cmd =~ /\b(?:agent_land|land_enqueue)\b/;
	return 1 if $cmd =~ /\b(?:cat|grep|rg|head|tail|ls|find|wc|stat|file|echo)\b/;
	return 1 if $cmd =~ /\bsed\s+-n(?:\s|$)/;
	return 1 if $cmd =~ /\bgit\s+(?:log|show|diff|status|blame)\b/;
	return 1 if $cmd =~ /\bperl\s+(?:-I\s*\S+\s+)*-c(?:\s|$)/;
	return 1 if $cmd =~ /where\.pl|tests_for|agent_help|code_index/;
	return 0;
}

# A reply that only looks: a read verb, a read-only batch (every item a look,
# including a survey-shaped terminal command), or a read-scope subagent. run
# and test are checks, not reads: they are not refused, but they do not reset
# the survey budget either.
our @CODING_SURVEY_READ_VERBS = qw(list read grep git tests_for locate help sql web_search web_fetch semantic screen webui);
sub coding_action_read_only {
	my ($action) = @_;
	return 0 unless ref $action eq 'HASH';
	if (ref $action->{'actions'} eq 'ARRAY') {
		return 0 unless @{ $action->{'actions'} };
		foreach my $item (@{ $action->{'actions'} }) {
			return 0 unless &coding_action_read_only($item);
		}
		return 1;
	}
	my $verb = $action->{'action'} // '';
	$verb = '' if ref $verb;
	return &coding_terminal_read_only($action->{'command'} // '') if $verb eq 'terminal';
	if ($verb eq 'agent') {
		my $scope = $action->{'scope'} // 'read';
		$scope = '' if ref $scope;
		return $scope eq 'write' ? 0 : 1;
	}
	my %read = map { $_ => 1 } @CODING_SURVEY_READ_VERBS;
	return $read{$verb} ? 1 : 0;
}

# Where a write or patch points: the top-level path plus any per-hunk paths.
# Pure.
sub coding_action_paths {
	my ($action) = @_;
	my @p;
	push @p, $action->{'path'} if defined $action->{'path'} && !ref $action->{'path'};
	if (ref $action->{'patches'} eq 'ARRAY') {
		for my $h (@{ $action->{'patches'} }) {
			push @p, $h->{'path'} if ref $h eq 'HASH' && defined $h->{'path'} && !ref $h->{'path'};
		}
	}
	return @p;
}

# A path that is gitignored scratch or outside the tree: a write there does not
# change the tracked work, so it must not reset the survey budget. Covers the
# .shots/ checkpoint and conventional build/temp locations. Pure.
sub coding_path_scratch {
	my ($path) = @_;
	return 0 unless defined $path && !ref $path && length $path;
	my $p = "$path";
	$p =~ s{\\}{/}g;
	$p =~ s{^\./}{};
	return 1 if $p =~ m{(?:^|/)\.shots(?:/|$)};
	return 1 if $p =~ m{(?:^|/)\.pio(?:/|$)};
	return 1 if $p =~ m{(?:^|/)node_modules(?:/|$)};
	return 1 if $p =~ m{^/(?:tmp|var/tmp)/};
	return 0;
}

# A turn that changes the tree (or ships it) resets the survey budget. A refused
# or no-op write/patch does not, and neither does a write to a gitignored
# scratch/checkpoint path: those count as an ordinary turn. A write-scope
# subagent is delegation, not a tracked write by this turn. Pure.
sub coding_action_progress {
	my ($action, $obs) = @_;
	return 0 unless ref $action eq 'HASH';
	return 0 if ref $action->{'actions'} eq 'ARRAY';
	return 0 if defined $obs && $obs =~ /^(?:refused:|no change\b)/;
	my $verb = $action->{'action'} // '';
	$verb = '' if ref $verb;
	if ($verb eq 'write' || $verb eq 'patch') {
		my @paths = &coding_action_paths($action);
		return 0 if @paths && !grep { !&coding_path_scratch($_) } @paths;
		return 1;
	}
	return 1 if $verb =~ /^(?:bump|commit|learn)$/;
	return 0;
}

# A tool whose own model call can evict the run's KV/prefix cache: a subagent
# runs another context of the coding model, `screen`/`webui` ask the vision
# role, and `semantic` embeds through the same daemon. The run refreshes its
# context after one of these returns so the next turn is served from the cache
# rather than re-reading the conversation. Pure.
our @CODING_CACHE_EVICT_VERBS = qw(agent semantic screen webui);
sub coding_action_evicts_cache {
	my ($action) = @_;
	return 0 unless ref $action eq 'HASH';
	my %evict = map { $_ => 1 } @CODING_CACHE_EVICT_VERBS;
	if (ref $action->{'actions'} eq 'ARRAY') {
		return 1 if grep { ref $_ eq 'HASH' && $evict{ $_->{'action'} // '' } } @{ $action->{'actions'} };
	}
	return $evict{ $action->{'action'} // '' } ? 1 : 0;
}

# The next survey streak after one turn. A progress turn resets it; a refused
# turn leaves it alone (it never looked); a read-only turn advances it; any
# other turn (a run, a test, a non-read terminal) is work of a kind, so it
# leaves the streak where it was rather than counting as another look. Pure.
sub coding_survey_streak {
	my ($streak, $action, $refused, $obs) = @_;
	$streak = (defined $streak && !ref $streak && "$streak" =~ /^\d+$/) ? $streak + 0 : 0;
	return $streak if $refused;
	return 0 if &coding_action_progress($action, $obs);
	return $streak + 1 if &coding_action_read_only($action);
	return $streak;
}

# One line of a turn's reasoning carried into the next turn's window. The
# reasoning itself is never fed back (only ACTION/OBSERVATION lines are), so
# without this the model re-derives its plan from scratch every turn and the
# panel's thinking reads as if it had lost the assignment. The last substantial
# paragraph is the decision the reasoning reached; cap it at a line's worth.
# Pure.
sub coding_reasoning_digest {
	my ($text) = @_;
	return '' if !defined $text || ref $text;
	$text = "$text";
	return '' unless $text =~ /\S/;
	my @paras = grep { length $_ }
		map { my $p = "$_"; $p =~ s/^\s+|\s+$//g; $p =~ s/\s+/ /g; $p }
		split /\n\s*\n/, $text;
	my @substantial = grep { length $_ >= 20 } @paras;
	my $pick = @substantial ? $substantial[-1]
		: (@paras ? $paras[-1] : '');
	return '' unless length $pick;
	if (length($pick) > 320) {
		my $cut = substr($pick, 0, 317);
		$cut =~ s/\s*\S*$// if $cut =~ /\s\S/;
		$cut =~ s/\s+$//;
		$pick = substr($cut, 0, 317) . '...';
	}
	return $pick;
}

# A bounded handoff appendix for an incomplete run's final answer: what it
# read (with ranges), what it wrote, the last things it saw, and why it
# stopped. The final answer is the next run's memory (the thread turns are
# resent, the steps are not), so without this an extension re-surveys the
# same files at full price. Pure over the step list.
sub coding_run_handoff {
	my ($steps, $reason) = @_;
	$steps = [] unless ref $steps eq 'ARRAY';
	$reason = (defined $reason && !ref $reason) ? "$reason" : '';
	$reason =~ s/\s+/ /g;
	$reason =~ s/^\s+|\s+$//g;
	$reason = substr($reason, 0, 297) . '...' if length($reason) > 300;
	my (@reads, %seen_read, @writes, %seen_write, @last_obs);
	my $visit;
	$visit = sub {
		my ($action) = @_;
		return unless ref $action eq 'HASH';
		if (ref $action->{'actions'} eq 'ARRAY') {
			&{$visit}($_) foreach @{ $action->{'actions'} };
			return;
		}
		my $verb = $action->{'action'} // '';
		return if ref $verb;
		my $path = $action->{'path'} // $action->{'name'} // '';
		$path = '' if ref $path;
		if ($verb eq 'read' && length $path) {
			my $entry = $path;
			if (defined $action->{'offset'} && !ref $action->{'offset'}
				&& defined $action->{'limit'} && !ref $action->{'limit'}) {
				$entry .= ' (offset ' . $action->{'offset'} . ', limit ' . $action->{'limit'} . ')';
			}
			push @reads, $entry unless $seen_read{$entry}++;
		}
		elsif ($verb =~ /^(?:write|patch|commit|bump)$/ && length $path) {
			push @writes, $path unless $seen_write{$path}++;
		}
	};
	foreach my $step (@{$steps}) {
		next unless ref $step eq 'HASH';
		&{$visit}($step->{'action'});
		my $obs = $step->{'observation'};
		if (defined $obs && !ref $obs && "$obs" =~ /\S/) {
			my $flat = "$obs";
			$flat =~ s/\s+/ /g;
			$flat =~ s/^\s+|\s+$//g;
			$flat = substr($flat, 0, 237) . '...' if length($flat) > 240;
			push @last_obs, $flat;
		}
	}
	@reads = @reads[0 .. 11] if @reads > 12;
	@writes = @writes[0 .. 7] if @writes > 8;
	@last_obs = @last_obs[-2 .. -1] if @last_obs > 2;
	my @lines;
	push @lines, 'Reads: ' . join('; ', @reads) if @reads;
	push @lines, 'Writes: ' . join('; ', @writes) if @writes;
	push @lines, 'Last observations: ' . join(' | ', @last_obs) if @last_obs;
	push @lines, 'Stopped: ' . $reason if length $reason;
	return '' unless @lines;
	my $text = join("\n", @lines);
	if (length($text) > 1600) {
		my $cut = substr($text, 0, 1597);
		$cut =~ s/\s*\S*$// if $cut =~ /\s\S/;
		$cut =~ s/\s+$//;
		$text = substr($cut, 0, 1597) . '...';
	}
	return $text;
}

# Whether a thread has grown enough that its next run should compact before it
# starts. The whole thread is re-sent on every model call, so past this size the
# cost is paid on every turn; a compacted thread keeps the meaning in one
# handoff note and its last two turns. A normal thread is left alone, and the
# threshold is high enough that a quick follow-up never pays for a summary.
#
# The size gate applies at any turn count: a two-turn thread carrying a large
# log is as expensive as a long one. The turn gate still compacts a long thread
# of small turns.
our $coding_compact_chars = 96000;
sub coding_compact_wanted {
	my ($turns) = @_;
	return 0 unless ref $turns eq 'ARRAY';
	my $chars = 0;
	foreach my $m (@{$turns}) {
		next unless ref $m eq 'HASH';
		my $text = defined $m->{'content'} ? "$m->{'content'}" : '';
		$chars += length $text;
	}
	return 1 if $chars >= $coding_compact_chars;
	return 0 if @{$turns} < 20;
	return 1 if @{$turns} >= 24;
	return 0;
}

# Whether the automatic code-index hint belongs in this run's prompt. The hint
# costs prompt tokens on every turn, so only a vague first ask earns it: a task
# that already names a path or a symbol tells the agent exactly where to look,
# and a follow-up already has the thread in context. Pure, so the rule can be
# tested without a repo or a model.
sub coding_semantic_hint_wanted {
	my ($task, $turns) = @_;
	return 0 if defined $turns && $turns > 0;
	$task = '' unless defined $task;
	foreach my $token ( split /\s+/, $task ) {
		$token =~ s/^[^\w.\/~-]+|[^\w.\/~-]+$//g;
		next unless length $token;
		# A path: a source extension, two or more slashes, or an explicit
		# `./`, `~/` or `/` prefix. A bare `on/off` or `24/7` is prose, not a path.
		my $slashes = () = $token =~ m{/}g;
		return 0 if $token =~ /\.(?:pm|pl|js|ep|t|jawncode)$/i
			|| $slashes >= 2
			|| $token =~ m{^(?:\./|~/|/)};
		# A snake_case identifier, long enough to be a symbol rather than prose.
		return 0 if $token =~ /_/ && length($token) > 6;
		# A camelCase or PascalCase identifier with two or more humps.
		my $humps = () = $token =~ /[a-z0-9][A-Z]/g;
		return 0 if $humps >= 2;
	}
	return 1;
}

# Which semantic delivery this run is under - the explicit tool, the automatic
# prompt block, both, or neither - from the two machine settings. Snapshotted
# into the run state at start so the ledger can price each mode afterwards
# (scripts/coding_tools_audit.pl); a run whose settings flip mid-flight keeps
# the mode it started under.
sub coding_semantic_mode {
	my $tool = eval { &subs::code_index_enabled() } ? 1 : 0;
	my $block = eval { &subs::code_index_prompt_enabled() } ? 1 : 0;
	return $tool && $block ? 'both' : $tool ? 'tool' : $block ? 'block' : 'off';
}

# Per-verb step counts for a run's steps: what the panel summary shows beside
# the call count, and what the audit averages per mode. Pure.
sub coding_tool_counts {
	my ($steps) = @_;
	my %counts;
	return \%counts unless ref $steps eq 'ARRAY';
	foreach my $step (@{$steps}) {
		next unless ref $step eq 'HASH' && ref $step->{'action'} eq 'HASH';
		my $verb = $step->{'action'}{'action'} // '';
		next unless length $verb;
		$counts{$verb}++;
		$counts{'symread'}++
			if $verb eq 'read' && defined $step->{'action'}{'symbol'} && length "$step->{'action'}{'symbol'}";
	}
	return \%counts;
}

# What a terminal command could destroy, in the person's words, or '' for a
# command that only reads or runs something ordinary. The list is deliberately
# concrete: the tool description names the same shapes, and the run stages any
# match for the person's yes rather than trusting the model to ask by itself.
# A match is a proposal, not a verdict on the command's intent.
our @CODING_TERMINAL_RISK = (
	[ qr/(?:^|[;&|(]\s*)rm\s/, 'deletes files (rm)' ],
	[ qr/(?:^|[;&|(]\s*)mv\s/, 'moves or overwrites files (mv)' ],
	[ qr/(?:^|[;&|(]\s*)(?:dd|mkfs(?:\.\w+)?|shred|wipefs|fdisk|parted)\b/,
		'writes to a disk or destroys its contents' ],
	[ qr/(?:^|[;&|(]\s*)truncate\s/, 'empties a file (truncate)' ],
	[ qr/(?:^|[;&|(]\s*)sudo\b|\bdoas\b/, 'runs as root (sudo)' ],
	[ qr/(?:^|[;&|(]\s*)chmod\s|\bchown\s/, 'changes ownership or permissions (chmod/chown)' ],
	[ qr/\|\s*(?:sudo\s+)?(?:ba|da|z|k|fi)?sh\b/, 'pipes into a shell' ],
	[ qr/\bgit\s+reset\s+--hard\b/, 'discards uncommitted work (git reset --hard)' ],
	[ qr/\bgit\s+clean\s+-[A-Za-z]*f/, 'deletes untracked files (git clean -f)' ],
	[ qr/\bgit\s+(?:push\s+(?:--force|-f)\b|branch\s+-D\b)/,
		'rewrites or deletes remote branch history' ],
	[ qr/\bdrop\s+(?:table|database|index|view)\b/i, 'drops a database object (SQL drop)' ],
	[ qr/\btruncate\s+table\b/i, 'empties a table (SQL truncate)' ],
	[ qr/\bdelete\s+from\b/i, 'deletes database rows (SQL delete)' ],
	[ qr/>>?\s*\/(?:etc|usr|bin|sbin|boot|lib|opt|var\/lib|System)\//,
		'redirects output into a system path' ],
	# A redirect to /dev/null (or /dev/stdout, /dev/stderr) is a quiet
	# diagnostic, not a write; a redirect to a disk device is the dangerous one.
	[ qr/>>?\s*\/dev\/(?:sd|hd|nvme|disk|mmcblk|mapper)\w*/,
		'writes to a disk device' ],
	[ qr/\b(?:shutdown|reboot|halt|poweroff)\b/, 'stops the machine' ],
);

# Where a diagnostic verb's host names a machine. '' and 'local' and this
# machine's own signatorial are local; any other name must be a dialable
# remote_machines peer (its row carries a manager URL). Returns (host, error):
# host is 'local' or the peer signatorial, error is '' or why it was refused.
sub coding_host_peer {
	my ($host) = @_;
	$host = (defined $host && !ref $host) ? "$host" : '';
	$host =~ s/^\s+|\s+$//g;
	$host =~ s/[^A-Za-z0-9_-]//g;
	return ('local', '') if !length $host || lc($host) eq 'local';
	my $me = eval { &subs::agent_host_sig() } // '';
	return ('local', '') if length $me && $host eq $me;
	my $rm = eval { &subs::db_select('remote_machines', undef, { signatorial => $host })->hashes->[0] };
	return ('', 'unknown host ' . $host . '; the host is local or a known remote_machines peer')
		unless $rm && length($rm->{'manager'} // '');
	return ($host, '');
}

# A small PATH lookup for the diagnostics helpers: first executable file, or ''.
sub coding_tool_which {
	my ($name) = @_;
	$name = '' unless defined $name;
	return '' unless length $name;
	for my $dir ( split /:/, ($ENV{'PATH'} // '/usr/local/bin:/usr/bin:/bin') ) {
		next unless length $dir;
		return "$dir/$name" if -f "$dir/$name" && -x "$dir/$name";
	}
	return '';
}

# Capture what is on this machine's screen and shrink it to a small WebP the
# vision model can read (max 1024x1024, quality 82 - docs/AGENTS-agent-work.md).
# With `file` it skips the capture and shrinks that existing image instead
# (webui probe screenshots). Returns { ok, mime, data (base64), bytes, width,
# height, display } or { ok => 0, error }. Never dies.
sub coding_screen_grab {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $src = (defined $opt->{'file'} && !ref $opt->{'file'} && length $opt->{'file'}) ? "$opt->{'file'}" : undef;
	my $tmpdir = File::Temp->newdir(CLEANUP => 1);
	my $dir = "$tmpdir";
	my $png = defined $src ? $src : "$dir/capture.png";
	return { ok => 0, error => 'no image file to shrink' } if defined $src && !-s $png;
	my $display = '';
	if (!defined $src) {
		my $want = (defined $opt->{'display'} && !ref $opt->{'display'}) ? "$opt->{'display'}" : '';
		$want =~ s/^\s+|\s+$//g;
		$want = ':' . $want if length $want && $want =~ /^\d+(?:\.\d+)?$/;
		return { ok => 0, error => 'display must look like :0 or :0.0' }
			if length $want && $want !~ /^:[0-9]+(?:\.[0-9]+)?$/;
		$display = $want;
		if (!length $display && ($ENV{'DISPLAY'} // '') =~ /^:[0-9]+(?:\.[0-9]+)?$/) {
			$display = $ENV{'DISPLAY'};
		}
		if (!length $display) {
			my $set = eval { &subs::setting_grabber({ app => 'teletype', setting => 'display' }) } // '';
			$display = ":$1" if defined $set && $set =~ /^:?(\d+(?:\.\d+)?)$/;
		}
		if (!length $display && -S '/tmp/.X11-unix/X0') { $display = ':0'; }
		$display = ':0' unless length $display;
		my %env = ( 'DISPLAY' => $display );
		my $auth = $ENV{'XAUTHORITY'} // '';
		if (!length $auth) {
			my $set = eval { &subs::setting_grabber({ app => 'teletype', setting => 'xauthority' }) } // '';
			$auth = $set if defined $set && -r $set;
		}
		my $home_auth = &subs::home('~/.Xauthority');
		$auth = $home_auth if (!length $auth || !-r $auth) && -r $home_auth;
		$env{'XAUTHORITY'} = $auth if length $auth;
		my ($cmd, $label);
		my $import = &coding_tool_which('import');
		my $scrot = &coding_tool_which('scrot');
		my $gnome = &coding_tool_which('gnome-screenshot');
		my $grim = &coding_tool_which('grim');
		if (length $import) { $cmd = [ $import, '-window', 'root', $png ]; $label = 'import'; }
		elsif (length $scrot) { $cmd = [ $scrot, '-o', $png ]; $label = 'scrot'; }
		elsif (length $gnome) { $cmd = [ $gnome, '-f', $png ]; $label = 'gnome-screenshot'; }
		elsif (length $grim && ($ENV{'WAYLAND_DISPLAY'} // '') ne '') {
			$cmd = [ $grim, $png ]; $label = 'grim'; delete $env{'DISPLAY'};
		}
		else {
			return { ok => 0, error => 'no screen capture tool on this machine (need ImageMagick import, scrot or gnome-screenshot)' };
		}
		my $run = eval {
			&subs::subprocessor_command($cmd, {
				name => 'screen capture', stdout => 'capture', stderr => 'stdout',
				warranty => '20s', env => \%env,
			}) };
		$run = { ok => 0, error => 'screen capture could not start' } unless ref $run eq 'HASH';
		if (!-s $png) {
			my $why = $run->{'timed_out'} ? 'the capture timed out'
				: (($run->{'output'} // $run->{'error'} // '') =~ s/\s+/ /gr);
			$why = 'no image was written' unless length $why;
			return { ok => 0, error => "screen capture on display $display failed ($label): $why" };
		}
	}
	my $conv = &coding_tool_which('magick') || &coding_tool_which('convert');
	return { ok => 0, error => 'ImageMagick convert is not installed' } unless length $conv;
	my $webp = "$dir/screen.webp";
	my $cr = eval {
		&subs::subprocessor_command([ $conv, $png, '-resize', '1024x1024>', '-quality', '82', $webp ], {
			name => 'screen resize', stdout => 'capture', stderr => 'stdout', warranty => '20s',
		}) };
	$cr = {} unless ref $cr eq 'HASH';
	if (!-s $webp) {
		my $why = (($cr->{'output'} // $cr->{'error'} // '') =~ s/\s+/ /gr);
		$why = 'no WebP was written' unless length $why;
		return { ok => 0, error => 'could not convert the screenshot: ' . substr($why, 0, 400) };
	}
	my ($width, $height) = (0, 0);
	my $id = &coding_tool_which('identify');
	if (length $id) {
		my $ir = eval { &subs::subprocessor_command([ $id, '-format', '%w %h', $webp ], {
			name => 'screen size', stdout => 'capture', stderr => 'stdout', warranty => '10s' }) };
		($width, $height) = ($1 + 0, $2 + 0) if ref $ir eq 'HASH' && ($ir->{'output'} // '') =~ /^\s*(\d+)\s+(\d+)/;
	}
	my $raw = '';
	if (open(my $fh, '<:raw', $webp)) {
		local $/;
		$raw = <$fh> // '';
		close $fh;
	}
	return { ok => 0, error => 'the resized screenshot was unreadable' } unless length $raw;
	return {
		ok      => 1,
		mime    => 'image/webp',
		data    => MIME::Base64::encode_base64($raw, ''),
		bytes   => length $raw,
		width   => $width,
		height  => $height,
		display => $display,
	};
}

# Turn a screenshot grab into words the Coding agent can read: ask the house's
# Vision role (visual_assistant) about it, and add local tesseract OCR as the
# fallback and exact-text supplement. Never dies.
sub coding_screen_describe {
	my ($grab, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	return 'screen capture failed: ' . ($grab->{'error'} // 'unknown error')
		unless ref $grab eq 'HASH' && $grab->{'ok'};
	my $question = (defined $opt->{'question'} && !ref $opt->{'question'}) ? "$opt->{'question'}" : '';
	$question =~ s/^\s+|\s+$//g;
	$question = 'Describe what is visible on this screen for a software engineer diagnosing the JawnOS WebUI or desktop. Name the window or page, what state it is in, any visible error message, dialog, blank or broken area, and transcribe the key visible words.'
		unless length $question;
	my ($vision, $verr) = ('', '');
	eval {
		my ($text, $err) = &subs::ai_chat_role(
			'visual_assistant',
			[ { role => 'system', content => 'You look at screenshots of a computer screen and report exactly what is visible. Be concise and factual. Transcribe error text exactly; do not guess text you cannot read.' },
			  { role => 'user', content => $question,
			    images => [ { data => $grab->{'data'}, mime => ($grab->{'mime'} || 'image/webp') } ] } ],
			&subs::ai_role_thinking_effective('visual_assistant')
		);
		$vision = defined $text ? "$text" : '';
		$verr = defined $err ? "$err" : '';
		1;
	} or do { $verr = "$@" unless length $verr; };
	my $ocr = '';
	my $ocr_ran = 0;
	my $want_ocr = exists $opt->{'ocr'} ? $opt->{'ocr'} : 1;
	if ($want_ocr) {
		my $tess = &coding_tool_which('tesseract');
		if (length $tess) {
			$ocr_ran = 1;
			my $td = File::Temp->newdir(CLEANUP => 1);
			my $f = "$td/screen.webp";
			if (open(my $fh, '>:raw', $f)) {
				print {$fh} MIME::Base64::decode_base64($grab->{'data'});
				close $fh;
				my $r = eval { &subs::subprocessor_command([ $tess, $f, 'stdout' ], {
					name => 'screen ocr', stdout => 'capture', stderr => 'stdout', warranty => '25s' }) };
				$ocr = (ref $r eq 'HASH' ? ($r->{'output'} // '') : '');
				$ocr =~ s/\s+/ /g;
				$ocr =~ s/^\s+|\s+$//g;
				$ocr = substr($ocr, 0, 1800);
			}
		}
	}
	my @out;
	my $disp = length($grab->{'display'} // '') ? " display $grab->{'display'}" : '';
	my $dim = ($grab->{'width'} && $grab->{'height'}) ? " ($grab->{'width'}x$grab->{'height'})" : '';
	push @out, "Screenshot$disp$dim:";
	if (length $vision) { push @out, $vision; }
	elsif (length $verr) { push @out, "Vision model unavailable: $verr"; }
	else { push @out, 'Vision model returned nothing.'; }
	push @out, "OCR text: $ocr" if length $ocr;
	push @out, '(no OCR tool installed)' if !$ocr_ran;
	my $text = join "\n", @out;
	$text = substr($text, 0, 6000) . "\n... [trimmed]" if length($text) > 6000;
	return $text;
}


# The storage half of a WebUI page snapshot, shared by the headless probe and
# the live page report: localStorage/sessionStorage (masked values), IndexedDB
# databases/stores/counts/sample keys, Service Workers, Cache Storage, cookie
# names and the storage estimate.
sub coding_webui_storage_lines {
	my ($st) = @_;
	$st = {} unless ref $st eq 'HASH';
	my @lines;
					for my $key (qw(localStorage sessionStorage)) {
				my $items = ref $st->{$key} eq 'ARRAY' ? $st->{$key} : [];
				push @lines, "$key: " . scalar(@{$items}) . ' item(s)'
					. (defined $st->{$key . 'Error'} ? " (error: $st->{$key . 'Error'})" : '');
				if (@{$items}) {
					my $cap = @{$items} > 15 ? 14 : $#{$items};
					push @lines, map { '  - ' . ($_->{'key'} // '') . ' = ' . substr(($_->{'value'} // ''), 0, 200) } @{$items}[0 .. $cap];
					push @lines, '  ... ' . (@{$items} - 15) . ' more' if @{$items} > 15;
				}
			}
			my $idb = ref $st->{'indexedDB'} eq 'ARRAY' ? $st->{'indexedDB'} : [];
			push @lines, 'IndexedDB: ' . scalar(@{$idb}) . ' database(s)'
				. (defined $st->{'indexedDBError'} ? " (error: $st->{'indexedDBError'})" : '');
			if (@{$idb}) {
				my $cap = @{$idb} > 12 ? 11 : $#{$idb};
				foreach my $db ( @{$idb}[0 .. $cap] ) {
					next unless ref $db eq 'HASH';
					my @stores;
					foreach my $s ( @{ ref $db->{'stores'} eq 'ARRAY' ? $db->{'stores'} : [] } ) {
						next unless ref $s eq 'HASH';
						my $line = ($s->{'name'} // '?') . '(' . (defined $s->{'count'} ? $s->{'count'} : '?') . ')';
						$line .= ' keys: ' . join(', ', @{$s->{'keys'}}) if ref $s->{'keys'} eq 'ARRAY' && @{$s->{'keys'}};
						push @stores, $line;
					}
					push @lines, '  - ' . ($db->{'name'} // '?') . ' v' . ($db->{'version'} // '?') . ': ' . (@stores ? join('; ', @stores) : '(no stores)');
				}
			}
			my $sws = ref $st->{'serviceWorkers'} eq 'ARRAY' ? $st->{'serviceWorkers'} : [];
			push @lines, 'Service workers: ' . scalar(@{$sws})
				. (defined $st->{'serviceWorkersError'} ? " (error: $st->{'serviceWorkersError'})" : '');
			if (@{$sws}) {
				my $cap = @{$sws} > 10 ? 9 : $#{$sws};
				foreach my $sw ( @{$sws}[0 .. $cap] ) {
					next unless ref $sw eq 'HASH';
					push @lines, '  - scope ' . ($sw->{'scope'} // '') . ' active=' . ($sw->{'active'} // 'none')
						. (($sw->{'waiting'} // '') ne '' ? ' waiting=' . $sw->{'waiting'} : '')
						. (($sw->{'installing'} // '') ne '' ? ' installing=' . $sw->{'installing'} : '');
				}
			}
			my $caches = ref $st->{'caches'} eq 'ARRAY' ? $st->{'caches'} : [];
			push @lines, 'Cache Storage: ' . (@{$caches} ? join(', ', @{$caches}) : 'none')
				. (defined $st->{'cacheStorageError'} ? " (error: $st->{'cacheStorageError'})" : '');
			push @lines, 'Cookies: ' . ($st->{'cookieCount'} // 0) . ' name(s) (names only): '
				. join(', ', @{ ref $st->{'cookieNames'} eq 'ARRAY' ? $st->{'cookieNames'} : [] });

			if (ref $st->{'estimate'} eq 'HASH') {
				push @lines, 'Storage estimate: used ' . ($st->{'estimate'}{'usageBytes'} // 0) . 'B of quota ' . ($st->{'estimate'}{'quotaBytes'} // 0) . 'B';
			}
	return @lines;
}

# Load the JawnOS WebUI once in headless Chromium (scripts/webui_probe.js, over
# CDP) using this machine's live box-office ticket, and report what happened:
# final URL, title, DOM state, visible text snippet, console errors/warnings,
# uncaught exceptions, failed requests, bad responses, and a screenshot shrunk
# to a WebP grab. The ticket secret never leaves this sub. Never dies.
sub coding_webui_probe {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $node = &coding_tool_which('node');
	if (!length $node) {
		my $cand = &subs::home('~/.local/opt/node/bin/node');
		$node = $cand if length $cand && -x $cand;
	}
	return { ok => 0, error => 'node is not installed on this machine (needed for the live WebUI probe)' }
		unless length $node;
	my $repo = '';
	for my $cand ( (eval { &subs::coding_repo() } // ''), &subs::home('~/jawnos') ) {
		next unless defined $cand && length $cand;
		if (-f "$cand/scripts/webui_probe.js") { $repo = $cand; last; }
	}
	return { ok => 0, error => 'scripts/webui_probe.js was not found in the repo' } unless length $repo;
	my $path = (defined $opt->{'path'} && !ref $opt->{'path'}) ? "$opt->{'path'}" : '';
	$path =~ s/^\s+|\s+$//g;
	$path = '' unless $path =~ m{^/[A-Za-z0-9_\-./?=&%]*$};
	my $url = '';
	for my $cand ( "$repo/.shots/ticket.txt", &subs::home('~/jawnos/.shots/ticket.txt'), &subs::home('~/.local/share/jawnos/.shots/ticket.txt') ) {
		next unless defined $cand && length $cand && -r $cand;
		open(my $fh, '<', $cand) or next;
		my $line = <$fh> // '';
		close $fh;
		$line =~ s/^\s+|\s+$//g;
		if ($line =~ m{^(https?://\S+)}) { $url = $1; last; }
	}
	my $ticket = length $url ? 1 : 0;
	if (!length $url) {
		my $port = '3000';
		if (open(my $cf, '<', "$repo/config.json")) {
			local $/;
			my $raw = <$cf> // '';
			close $cf;
			my $cfg = eval { decode_json($raw) };
			$port = "$cfg->{'port'}" if ref $cfg eq 'HASH' && ($cfg->{'port'} // '') =~ /^\d+$/;
		}
		$url = "https://127.0.0.1:$port/manager";
	}
	my $wait = (defined $opt->{'wait'} && "$opt->{'wait'}" =~ /^\d+$/) ? $opt->{'wait'} + 0 : 3200;
	$wait = 1000 if $wait < 1000;
	$wait = 15000 if $wait > 15000;
	my $tmp = File::Temp->newdir(CLEANUP => 1);
	my $out = "$tmp";
	my $run = eval {
		&subs::subprocessor_command([ $node, "$repo/scripts/webui_probe.js", $url, $out, $path, "$wait" ], {
			name => 'webui probe', stdout => 'capture', stderr => 'stdout', warranty => '70s',
		}) };
	$run = {} unless ref $run eq 'HASH';
	my $json = '';
	if (open(my $fh, '<:raw', "$out/probe.json")) {
		local $/;
		$json = <$fh> // '';
		close $fh;
	}
	my $data = length $json ? eval { decode_json($json) } : undef;
	if (ref $data ne 'HASH') {
		my $why = $run->{'timed_out'} ? 'the probe timed out'
			: (($run->{'output'} // $run->{'error'} // '') =~ s/\s+/ /gr);
		$why = 'no probe result was written' unless length $why;
		return { ok => 0, error => 'webui probe failed: ' . substr($why, 0, 500) };
	}
	my $image;
	if (($data->{'screenshot'} // '') ne '' && -s $data->{'screenshot'}) {
		$image = &coding_screen_grab({ file => $data->{'screenshot'} });
	}
	delete $data->{'screenshot'};
	delete $data->{'url'};
	return { ok => 1, data => $data, image => $image, ticket => $ticket };
}

# Ask the real pages connected to this machine's manager for a live snapshot via
# the `webuiDiag` console command (public/js/universal/09_webui_diag.js), wait
# for their answers in ~/.president/webui_diag, and report them in compact text:
# frame pacing over the window and the rolling last-3-minutes history, video
# playback quality/buffering/drift, console ring, resource timing, JS heap and
# the real browser profile's storage/IndexedDB/Service Workers. Never dies.
sub coding_webui_live_report {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $seconds = (defined $opt->{'seconds'} && "$opt->{'seconds'}" =~ /^\d+(?:\.\d+)?$/) ? $opt->{'seconds'} + 0 : 4;
	$seconds = 1 if $seconds < 1;
	$seconds = 15 if $seconds > 15;
	my $wait = (defined $opt->{'wait'} && "$opt->{'wait'}" =~ /^\d+$/) ? $opt->{'wait'} + 0 : 0;
	$wait = int($seconds) + 5 if $wait < int($seconds) + 2;
	$wait = 30 if $wait > 30;
	my $host = eval { &subs::machine_hostname() } // '';
	my $sig = eval { &subs::agent_host_sig() } // '';
	my $dir = &subs::home('~/.president/webui_diag');
	eval { File::Path::make_path($dir) } unless -d $dir;
	my $rid = 'd' . int(Time::HiRes::time() * 1000) . '_' . sprintf('%08x', int(rand(0xffffffff)));
	my ($sent, $send_err) = (0, '');
	eval {
		my $cmd = &Websocket::console_command('webuiDiag', $rid, $seconds);
		&Websocket::send('server', { console => $cmd });
		$sent = 1;
		1;
	} or do { $send_err = "$@"; $send_err =~ s/\s+/ /g; };
	my (@payloads, %seen);
	my $started = Time::HiRes::time();
	my $deadline = $started + $wait;
	while (Time::HiRes::time() < $deadline) {
		foreach my $file ( glob("$dir/${rid}_*.json") ) {
			next if $seen{$file}++;
			my $raw = '';
			if (open(my $fh, '<:raw', $file)) { local $/; $raw = <$fh> // ''; close $fh; }
			my $doc = length $raw ? eval { decode_json($raw) } : undef;
			push @payloads, $doc if ref $doc eq 'HASH' && ref $doc->{'snapshot'} eq 'HASH';
			unlink $file;
		}
		last if @payloads && Time::HiRes::time() >= $started + $seconds + 0.8;
		select(undef, undef, undef, 0.2);
	}
	unlink glob("$dir/${rid}_*.json");
	my @out;
	push @out, 'Live page diagnostics on ' . (length $host ? $host : 'this machine') . (length $sig ? " ($sig)" : '');
	if (!@payloads) {
		if (!$sent) {
			push @out, 'Could not ask the connected pages: ' . (length $send_err ? $send_err : 'the websocket send failed') . '. Is the manager websocket worker running?';
		}
		else {
			push @out, 'No connected live page answered within ' . $wait . 's. Open the JawnOS WebUI (the desktop app or a browser tab) on this machine and ask again; a page that is asleep or whose websocket is down cannot answer.';
		}
		return { ok => 1, text => join("\n", @out) };
	}
	my $n = 0;
	foreach my $doc ( @payloads ) {
		my $p = $doc->{'snapshot'};
		$n++;
		push @out, '--- page ' . $n . ': ' . ($p->{'href'} // '?') . ' | ' . ($p->{'title'} // '') . ' ---';
		my @meta;
		push @meta, 'surface ' . $p->{'surface'}
			if defined $p->{'surface'} && !ref $p->{'surface'} && length $p->{'surface'};
		push @meta, 'visibility ' . ($p->{'visibility'} // '?');
		push @meta, 'hidden' if $p->{'hidden'};
		push @meta, 'fullscreen' if $p->{'fullscreen'};
		push @meta, 'online=' . ($p->{'online'} ? 'yes' : 'no') if defined $p->{'online'};
		push @meta, 'viewport ' . ($p->{'viewport'}{'width'} // '?') . 'x' . ($p->{'viewport'}{'height'} // '?') . '@' . ($p->{'viewport'}{'dpr'} // 1)
			if ref $p->{'viewport'} eq 'HASH';
		push @meta, 'screen ' . ($p->{'screen'}{'width'} // '?') . 'x' . ($p->{'screen'}{'height'} // '?')
			if ref $p->{'screen'} eq 'HASH';
		push @out, 'Page: ' . join(' | ', @meta) if @meta;
		push @out, 'Client: ' . substr(($p->{'userAgent'} // ''), 0, 160) if length($p->{'userAgent'} // '');
		if (ref $p->{'hardware'} eq 'HASH') {
			my @hw;
			push @hw, ($p->{'hardware'}{'cores'} // 0) . ' cores' if defined $p->{'hardware'}{'cores'};
			push @hw, $p->{'hardware'}{'deviceMemoryGb'} . ' GB memory' if defined $p->{'hardware'}{'deviceMemoryGb'};
			push @out, 'Hardware: ' . join(', ', @hw) if @hw;
		}
		if (ref $p->{'windows'} eq 'HASH') {
			my $w = $p->{'windows'};
			my $apps = ref $w->{'apps'} eq 'ARRAY' ? $w->{'apps'} : [];
			my @an = map { ($_->{'app'} // '') . '(' . ($_->{'count'} // 0) . ')' } grep { ref $_ eq 'HASH' } @{$apps};
			push @out, 'Windows: ' . ($w->{'total'} // 0) . ' total, ' . ($w->{'open'} // 0) . ' open, '
				. ($w->{'minimized'} // 0) . ' minimized, ' . ($w->{'hidden'} // 0) . ' hidden'
				. (@an ? ' | apps: ' . join(', ', @an) : '');
		}
		if (ref $p->{'timers'} eq 'HASH') {
			my $tm = $p->{'timers'};
			my $secs = defined $tm->{'windowSeconds'} ? $tm->{'windowSeconds'} : ($p->{'sampleSeconds'} // '?');
			push @out, 'Timers: ' . ($tm->{'intervals'} // 0) . ' intervals live, ' . ($tm->{'timeouts'} // 0)
				. ' timeouts pending, ' . ($tm->{'rafs'} // 0) . ' rAF pending | in ' . $secs . 's: '
				. ($tm->{'intervalRuns'} // 0) . ' interval callbacks, ' . ($tm->{'timeoutRuns'} // 0)
				. ' timeout callbacks, ' . ($tm->{'rafRuns'} // 0) . ' rAF callbacks';
		}
		if (ref $p->{'connection'} eq 'HASH' && ($p->{'connection'}{'effectiveType'} // '') ne '') {
			push @out, 'Connection: ' . $p->{'connection'}{'effectiveType'}
				. (defined $p->{'connection'}{'downlinkMbps'} ? ', ~' . $p->{'connection'}{'downlinkMbps'} . ' Mbps' : '')
				. (defined $p->{'connection'}{'rttMs'} ? ', rtt ' . $p->{'connection'}{'rttMs'} . 'ms' : '')
				. ($p->{'connection'}{'saveData'} ? ', save-data' : '');
		}
		my $j = ref $p->{'jank'} eq 'HASH' ? $p->{'jank'} : {};
		push @out, 'Frame pacing (' . ($p->{'sampleSeconds'} // '?') . 's window): ' . ($j->{'frames'} // 0) . ' frames, '
			. ($j->{'fps'} // 0) . ' fps avg, avg frame ' . ($j->{'avgFrameMs'} // 0) . 'ms, p95 ' . ($j->{'p95FrameMs'} // 0)
			. 'ms, max gap ' . ($j->{'maxGapMs'} // 0) . 'ms, ' . ($j->{'jankyFrames'} // 0) . ' janky (>50ms), '
			. ($j->{'longFrames'} // 0) . ' long (>100ms)'
			. ($j->{'hiddenDuring'} ? ' [page hidden during window]' : '');
		my $lt = ref $p->{'longTasks'} eq 'HASH' ? $p->{'longTasks'} : {};
		if (($lt->{'count'} // 0) > 0) {
			push @out, 'Long tasks in window: ' . $lt->{'count'} . ' (' . ($lt->{'totalMs'} // 0) . 'ms total, worst ' . ($lt->{'maxMs'} // 0) . 'ms)';
		}
		my $hist = ref $p->{'history'} eq 'ARRAY' ? $p->{'history'} : [];
		my @vis = grep { ref $_ eq 'HASH' && !$_->{'hidden'} } @{$hist};
		my @recent = @vis > 60 ? @vis[-60 .. -1] : @vis;
		if (@recent) {
			my @bad = grep {
				($_->{'fps'} // 60) < 45 || ($_->{'jankyFrames'} // 0) > 0
					|| (ref $_->{'video'} eq 'HASH' && (($_->{'video'}{'droppedDelta'} // 0) > 0 || ($_->{'video'}{'stallsDelta'} // 0) > 0))
			} @recent;
			my @low = sort { ($a->{'fps'} // 999) <=> ($b->{'fps'} // 999) } @recent;
			my ($drop, $stalls, $stall_secs) = (0, 0, 0);
			foreach my $b ( @recent ) {
				next unless ref $b->{'video'} eq 'HASH';
				$drop += ($b->{'video'}{'droppedDelta'} // 0);
				$stalls += ($b->{'video'}{'stallsDelta'} // 0);
				$stall_secs++ if ($b->{'video'}{'stallsDelta'} // 0) > 0;
			}
			push @out, 'Last ' . scalar(@recent) . 's history: ' . scalar(@bad) . ' janky second(s), worst fps '
				. ($low[0]{'fps'} // '?') . ', video dropped +' . $drop . ', stalls ' . $stalls
				. ($stall_secs ? " in $stall_secs s" : '');
			if (@bad) {
				my @last = @bad > 8 ? @bad[-8 .. -1] : @bad;
				push @out, '  Janky seconds (most recent last):';
				foreach my $b ( @last ) {
					my $vid = ref $b->{'video'} eq 'HASH' ? $b->{'video'} : {};
					push @out, '   - ' . scalar(localtime($b->{'t'} // time)) . ': ' . ($b->{'fps'} // '?') . ' fps, max gap '
						. ($b->{'maxGapMs'} // '?') . 'ms, janky frames ' . ($b->{'jankyFrames'} // 0)
						. (($vid->{'droppedDelta'} // 0) ? ', video dropped +' . $vid->{'droppedDelta'} : '')
						. (($vid->{'stallsDelta'} // 0) ? ', video stalls +' . $vid->{'stallsDelta'} : '')
						. (defined $vid->{'bufferAhead'} ? ', buffer ' . $vid->{'bufferAhead'} . 's' : '');
				}
			}
		}
		my $vids = ref $p->{'videos'} eq 'ARRAY' ? $p->{'videos'} : [];
		if (@{$vids}) {
			push @out, 'Video (' . scalar(@{$vids}) . ' element(s)):';
			foreach my $v ( @{$vids} ) {
				next unless ref $v eq 'HASH';
				my $win = ref $v->{'window'} eq 'HASH' ? $v->{'window'} : {};
				my $state = $v->{'paused'} ? 'PAUSED' : ($v->{'ended'} ? 'ENDED' : 'playing');
				push @out, '  - ' . $state . ' readyState=' . ($v->{'readyState'} // '?') . ' netState=' . ($v->{'netState'} // '?')
					. ' ' . ($v->{'width'} // 0) . 'x' . ($v->{'height'} // 0) . ' rate=' . ($v->{'playbackRate'} // 1)
					. ' at ' . ($v->{'currentTime'} // 0) . 's' . (defined $v->{'duration'} ? '/' . $v->{'duration'} . 's' : '')
					. ' bufferAhead=' . ($v->{'bufferedAhead'} // 0) . 's' . ($v->{'visible'} ? '' : ' (not visible)');
				my @fr;
				push @fr, 'total=' . (defined $v->{'totalFrames'} ? $v->{'totalFrames'} : '?') if defined $v->{'totalFrames'};
				push @fr, 'dropped=' . (defined $v->{'droppedFrames'} ? $v->{'droppedFrames'} : '?') if defined $v->{'droppedFrames'};
				push @fr, 'corrupted=' . (defined $v->{'corruptedFrames'} ? $v->{'corruptedFrames'} : '?') if defined $v->{'corruptedFrames'};
				push @out, '    frames: ' . join(', ', @fr) if @fr;
				if (%{$win}) {
					my @w;
					push @w, 'wall ' . ($win->{'wallSeconds'} // '?') . 's';
					push @w, 'media advanced ' . ($win->{'mediaAdvance'} // '?') . 's';
					push @w, 'drift ' . ($win->{'driftSeconds'} // '?') . 's';
					push @w, 'dropped +' . ($win->{'droppedDelta'} // 0) if defined $win->{'droppedDelta'};
					push @w, 'stalls ' . ($win->{'stallsDelta'} // 0) if defined $win->{'stallsDelta'};
					push @out, '    this window: ' . join(', ', @w);
				}
				push @out, '    src: ' . ($v->{'src'} // '') if length($v->{'src'} // '');
			}
		}
		else {
			push @out, 'Video: none on this page';
		}
		my $logs = ref $p->{'console'} eq 'ARRAY' ? $p->{'console'} : [];
		my @errs = grep { ($_->{'level'} // '') eq 'error' } grep { ref $_ eq 'HASH' } @{$logs};
		my @warns = grep { ($_->{'level'} // '') eq 'warn' } grep { ref $_ eq 'HASH' } @{$logs};
		my @others = grep { ($_->{'level'} // '') eq 'log' } grep { ref $_ eq 'HASH' } @{$logs};
		if (@errs) {
			my @last = @errs > 8 ? @errs[-8 .. -1] : @errs;
			push @out, 'Console errors (last ' . scalar(@last) . ' of ' . scalar(@errs) . '):';
			push @out, map { '  - ' . substr(($_->{'message'} // ''), 0, 400) } @last;
		}
		if (@warns) {
			my @last = @warns > 5 ? @warns[-5 .. -1] : @warns;
			push @out, 'Console warnings (last ' . scalar(@last) . ' of ' . scalar(@warns) . '):';
			push @out, map { '  - ' . substr(($_->{'message'} // ''), 0, 300) } @last;
		}
		if (@others) {
			my @last = @others > 5 ? @others[-5 .. -1] : @others;
			push @out, 'Recent console logs: ' . join(' | ', map { substr(($_->{'message'} // ''), 0, 160) } @last);
		}
		push @out, 'Console ring: no errors or warnings captured.' unless @errs || @warns;
		my $res = ref $p->{'resources'} eq 'HASH' ? $p->{'resources'} : {};
		my $slow = ref $res->{'slowest'} eq 'ARRAY' ? $res->{'slowest'} : [];
		push @out, 'Resources: ' . ($res->{'count'} // 0) . ' entries, ' . ($res->{'totalTransferBytes'} // 0) . ' bytes transfer'
			. (@{$slow} ? '; slowest:' : '');
		if (@{$slow}) {
			my @last = @{$slow}[0 .. (@{$slow} > 5 ? 4 : $#{$slow})];
			push @out, map { '  - ' . ($_->{'durationMs'} // 0) . 'ms ' . ($_->{'transferBytes'} // 0) . 'B ' . substr(($_->{'name'} // ''), 0, 240) } @last;
		}
		my $mem = ref $p->{'memory'} eq 'HASH' ? $p->{'memory'} : undef;
		push @out, 'JS heap: used ' . ($mem->{'usedBytes'} // 0) . 'B of ' . ($mem->{'limitBytes'} // 0) . 'B' if $mem;
		push @out, 'DOM nodes: ' . ($p->{'domNodes'} // 0) if defined $p->{'domNodes'};
		push @out, &subs::coding_webui_storage_lines($p->{'storage'}) if ref $p->{'storage'} eq 'HASH' && %{$p->{'storage'}};
	}
	my $text = join("\n", @out);
	$text = substr($text, 0, 8000) . "\n... [trimmed]" if length($text) > 8000;
	return { ok => 1, text => $text };
}

# Ask the real pages connected to this machine's manager for a DOM snapshot
# via the `webuiDom` console command (public/js/universal/10_webui_dom.js),
# wait for their answers in ~/.president/webui_diag, and report compact text:
# page shape (surface, readyState, viewport, landmarks, windows, element counts,
# console, visible text), plus one literal CSS selector query and one visible-
# text search. No sample window, no JavaScript evaluation, no screenshot.
# Never dies.
sub coding_webui_dom_report {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $selector = (defined $opt->{'selector'} && !ref $opt->{'selector'}) ? "$opt->{'selector'}" : '';
	$selector =~ s/[\x00-\x1f\x7f]+/ /g;
	$selector =~ s/^\s+|\s+$//g;
	$selector = substr($selector, 0, 200);
	my $needle = (defined $opt->{'text'} && !ref $opt->{'text'}) ? "$opt->{'text'}" : '';
	$needle =~ s/[\x00-\x1f\x7f]+/ /g;
	$needle =~ s/^\s+|\s+$//g;
	$needle = substr($needle, 0, 200);
	my $wait = (defined $opt->{'wait'} && "$opt->{'wait'}" =~ /^\d+(?:\.\d+)?$/) ? $opt->{'wait'} + 0 : 5;
	$wait = 1 if $wait < 1;
	$wait = 30 if $wait > 30;
	my $host = eval { &subs::machine_hostname() } // '';
	my $sig = eval { &subs::agent_host_sig() } // '';
	my $dir = &subs::home('~/.president/webui_diag');
	eval { File::Path::make_path($dir) } unless -d $dir;
	my $rid = 'q' . int(Time::HiRes::time() * 1000) . '_' . sprintf('%08x', int(rand(0xffffffff)));
	my ($sent, $send_err) = (0, '');
	eval {
		my $cmd = &Websocket::console_command('webuiDom', $rid, $selector, $needle);
		&Websocket::send('server', { console => $cmd });
		$sent = 1;
		1;
	} or do { $send_err = "$@"; $send_err =~ s/\s+/ /g; };
	my (@payloads, %seen);
	my $started = Time::HiRes::time();
	my $deadline = $started + $wait;
	while (Time::HiRes::time() < $deadline) {
		foreach my $file ( glob("$dir/${rid}_*.json") ) {
			next if $seen{$file}++;
			my $raw = '';
			if (open(my $fh, '<:raw', $file)) { local $/; $raw = <$fh> // ''; close $fh; }
			my $doc = length $raw ? eval { decode_json($raw) } : undef;
			push @payloads, $doc if ref $doc eq 'HASH' && ref $doc->{'snapshot'} eq 'HASH';
			unlink $file;
		}
		last if @payloads && Time::HiRes::time() >= $started + 0.5;
		select(undef, undef, undef, 0.2);
	}
	unlink glob("$dir/${rid}_*.json");
	my @out;
	push @out, 'DOM snapshot on ' . (length $host ? $host : 'this machine') . (length $sig ? " ($sig)" : '');
	if (!@payloads) {
		if (!$sent) {
			push @out, 'Could not ask the connected pages: ' . (length $send_err ? $send_err : 'the websocket send failed') . '. Is the manager websocket worker running?';
		}
		else {
			push @out, 'No connected live page answered within ' . $wait . 's. Open the JawnOS WebUI (the desktop app or a browser tab) on this machine and ask again; a page that is asleep or whose websocket is down cannot answer.';
		}
		return { ok => 1, text => join("\n", @out) };
	}
	my $n = 0;
	foreach my $doc ( @payloads ) {
		my $p = $doc->{'snapshot'};
		$n++;
		push @out, '--- page ' . $n . ': ' . ($p->{'href'} // '?') . ' | ' . ($p->{'title'} // '') . ' ---';
		my @meta;
		push @meta, 'surface ' . ($p->{'surface'} // '?');
		push @meta, 'ready ' . ($p->{'readyState'} // '?');
		push @meta, 'visibility ' . ($p->{'visibility'} // '?');
		push @meta, 'hidden' if $p->{'hidden'};
		push @meta, 'fullscreen' if $p->{'fullscreen'};
		push @meta, 'viewport ' . ($p->{'viewport'}{'width'} // '?') . 'x' . ($p->{'viewport'}{'height'} // '?') . '@' . ($p->{'viewport'}{'dpr'} // 1)
			if ref $p->{'viewport'} eq 'HASH';
		push @out, 'Page: ' . join(' | ', @meta);
		my @client;
		push @client, substr($p->{'userAgent'}, 0, 160) if length($p->{'userAgent'} // '');
		push @client, $p->{'platform'} if length($p->{'platform'} // '');
		if (ref $p->{'hardware'} eq 'HASH') {
			push @client, ($p->{'hardware'}{'cores'} // 0) . ' cores' if defined $p->{'hardware'}{'cores'};
			push @client, $p->{'hardware'}{'deviceMemoryGb'} . ' GB memory' if defined $p->{'hardware'}{'deviceMemoryGb'};
		}
		push @out, 'Client: ' . join(' | ', @client) if @client;
		my $lm = ref $p->{'landmarks'} eq 'HASH' ? $p->{'landmarks'} : {};
		if (%{$lm}) {
			my @l;
			push @l, 'start menu ' . ($lm->{'startMenu'} ? 'yes' : 'no');
			push @l, 'taskbar ' . ($lm->{'taskbar'} ? 'yes' : 'no');
			push @l, 'desktop app ' . ($lm->{'desktop'} ? 'yes' : 'no');
			push @l, 'bridge ' . ($lm->{'bridge'} ? 'yes' : 'no');
			push @out, 'Landmarks: ' . join(' | ', @l);
		}
		if (ref $p->{'windows'} eq 'HASH') {
			my $w = $p->{'windows'};
			my $apps = ref $w->{'apps'} eq 'ARRAY' ? $w->{'apps'} : [];
			my @an = map { ($_->{'app'} // '') . '(' . ($_->{'count'} // 0) . ')' } grep { ref $_ eq 'HASH' } @{$apps};
			push @out, 'Windows: ' . ($w->{'total'} // 0) . ' total, ' . ($w->{'open'} // 0) . ' open, '
				. ($w->{'minimized'} // 0) . ' minimized, ' . ($w->{'hidden'} // 0) . ' hidden'
				. (@an ? ' | apps: ' . join(', ', @an) : '');
		}
		my $cnt = ref $p->{'counts'} eq 'HASH' ? $p->{'counts'} : {};
		if (%{$cnt}) {
			my @bits;
			for my $k (qw(buttons links inputs dialogs images videos canvases headings)) {
				push @bits, "$k " . ($cnt->{$k} // 0);
			}
			push @out, 'Elements: ' . join(', ', @bits) . ' | DOM nodes: ' . ($p->{'domNodes'} // 0);
		}
		elsif (defined $p->{'domNodes'}) {
			push @out, 'DOM nodes: ' . $p->{'domNodes'};
		}
		my $con = ref $p->{'console'} eq 'HASH' ? $p->{'console'} : {};
		if (%{$con}) {
			push @out, 'Console: ' . ($con->{'errors'} // 0) . ' errors, ' . ($con->{'warnings'} // 0)
				. ' warnings, ' . ($con->{'logs'} // 0) . ' logs';
			my $re = ref $con->{'recentErrors'} eq 'ARRAY' ? $con->{'recentErrors'} : [];
			if (@{$re}) {
				push @out, '  recent errors:';
				my $cap = @{$re} > 6 ? 5 : $#{$re};
				push @out, map { '  - ' . substr("$_", 0, 300) } @{$re}[0 .. $cap];
			}
			my $rw = ref $con->{'recentWarnings'} eq 'ARRAY' ? $con->{'recentWarnings'} : [];
			push @out, '  recent warnings: ' . join(' | ', map { substr("$_", 0, 160) } @{$rw}) if @{$rw};
		}
		my $vt = $p->{'visibleText'} // '';
		$vt = substr($vt, 0, 700) . '...' if length($vt) > 700;
		push @out, 'Visible text: ' . $vt if length $vt;
		if (ref $p->{'selector'} eq 'HASH') {
			my $q = $p->{'selector'};
			if (defined $q->{'error'} && length $q->{'error'}) {
				push @out, 'Selector "' . ($q->{'selector'} // '') . '": ERROR: ' . $q->{'error'};
			}
			else {
				push @out, 'Selector "' . ($q->{'selector'} // '') . '": ' . ($q->{'count'} // 0) . ' match(es)';
				my $matches = ref $q->{'matches'} eq 'ARRAY' ? $q->{'matches'} : [];
				foreach my $m ( @{$matches} ) {
					next unless ref $m eq 'HASH';
					my $line = '  - ' . ($m->{'tag'} // '?');
					$line .= '#' . $m->{'id'} if defined $m->{'id'} && length $m->{'id'};
					$line .= '.' . join('.', split /\s+/, $m->{'className'}) if defined $m->{'className'} && length $m->{'className'};
					$line .= ' [' . ($m->{'visible'} ? 'visible' : 'hidden') . ']';
					if (ref $m->{'rect'} eq 'HASH') {
						$line .= ' ' . $m->{'rect'}{'width'} . 'x' . $m->{'rect'}{'height'}
							. ' at ' . $m->{'rect'}{'x'} . ',' . $m->{'rect'}{'y'};
					}
					my @attrs;
					for my $k (qw(role type name ariaLabel title placeholder alt href)) {
						next unless defined $m->{$k} && !ref $m->{$k} && length $m->{$k};
						push @attrs, $k . '=' . $m->{$k};
					}
					for my $k (qw(disabled checked open expanded)) {
						push @attrs, $k if $m->{$k};
					}
					$line .= ' ' . join(' ', @attrs) if @attrs;
					$line .= ' "' . substr($m->{'text'} // '', 0, 160) . '"' if length($m->{'text'} // '');
					push @out, $line;
				}
			}
		}
		if (ref $p->{'textSearch'} eq 'HASH') {
			my $ts = $p->{'textSearch'};
			if ($ts->{'found'}) {
				push @out, 'Text "' . ($ts->{'text'} // '') . '": found (' . ($ts->{'count'} // 0) . ' occurrence(s))'
					. (length($ts->{'context'} // '') ? ' - "' . $ts->{'context'} . '"' : '');
			}
			else {
				push @out, 'Text "' . ($ts->{'text'} // '') . '": not found in visible text';
			}
		}
	}
	my $out_text = join("\n", @out);
	$out_text = substr($out_text, 0, 8000) . "\n... [trimmed]" if length($out_text) > 8000;
	return { ok => 1, text => $out_text };
}

# One diagnostic report about the JawnOS WebUI on this machine:
#   errors (default) - recent browser JS fatals from staged_fixes, browser
#                      error reports from the Terminal app's log, error-watch
#                      state, and recent error-looking lines from manager.log
#                      and pty.log;
#   logs             - tail of manager.log and pty.log, optional "lines"/"grep";
#   probe            - live headless Chromium load of the WebUI (path default
#                      the ticket landing, usually /manager) with console
#                      errors, exceptions, failed/bad requests and a screenshot;
#   dom              - DOM snapshot of the real connected page(s) with an
#                      optional literal CSS selector query and visible-text
#                      search (no sample window, no JS eval, no screenshot).
# Returns { ok, text, image? } or { ok => 0, error }. Never dies.
sub coding_webui_report {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $mode = lc((defined $opt->{'mode'} && !ref $opt->{'mode'}) ? "$opt->{'mode'}" : 'errors');
	$mode = 'errors' unless $mode =~ /^(?:errors|logs|probe|live|dom)$/;
	my $host = eval { &subs::machine_hostname() } // '';
	my $sig = eval { &subs::agent_host_sig() } // '';
	if ($mode eq 'live') {
		return &coding_webui_live_report($opt);
	}
	if ($mode eq 'dom') {
		return &coding_webui_dom_report($opt);
	}
	if ($mode eq 'probe') {
		my $p = &coding_webui_probe($opt);
		return { ok => 0, error => $p->{'error'} } unless $p->{'ok'};
		my $d = $p->{'data'} || {};
		my @out;
		push @out, 'Live WebUI probe' . (length $host ? " on $host" : '')
			. ($p->{'ticket'} ? ' (with the local ticket)' : ' (no ticket found; this may be the Gate page)');
		push @out, 'URL: ' . ($d->{'finalUrl'} // '') if length($d->{'finalUrl'} // '');
		push @out, 'Title: ' . ($d->{'title'} // '') . ' | readyState: ' . ($d->{'readyState'} // '')
			. ' | DOM nodes: ' . ($d->{'nodes'} // 0)
			. ' | start menu: ' . ($d->{'hasStartMenu'} ? 'yes' : 'NO');
		my $visible = $d->{'text'} // '';
		$visible = substr($visible, 0, 700) . '...' if length($visible) > 700;
		push @out, 'Visible text: ' . $visible if length $visible;
		my $errors = 0;
		for my $pair ( [ 'Exceptions', $d->{'exceptions'} ], [ 'Console errors', $d->{'consoleErrors'} ],
			[ 'Console warnings', $d->{'consoleWarnings'} ], [ 'Failed requests', $d->{'failedRequests'} ],
			[ 'Bad responses', $d->{'badResponses'} ] ) {
			my ($name, $list) = @{$pair};
			next unless ref $list eq 'ARRAY' && @{$list};
			$errors += scalar @{$list} unless $name eq 'Console warnings';
			push @out, "$name (" . scalar(@{$list}) . "):";
			my $cap = @{$list} > 12 ? 11 : $#{$list};
			push @out, map { '  - ' . substr("$_", 0, 500) } @{$list}[0 .. $cap];
		}
		push @out, 'No console errors, exceptions, failed requests or bad responses.'
			unless $errors;
		if (ref $d->{'consoleLogs'} eq 'ARRAY' && @{$d->{'consoleLogs'}}) {
			my $logs = $d->{'consoleLogs'};
			push @out, 'Console messages (' . scalar(@{$logs}) . '):';
			my $cap = @{$logs} > 10 ? 9 : $#{$logs};
			push @out, map { '  - ' . substr("$_", 0, 400) } @{$logs}[0 .. $cap];
		}
		my $net = ref $d->{'network'} eq 'ARRAY' ? $d->{'network'} : [];
		if (@{$net}) {
			my ($bad, $bytes) = (0, 0);
			foreach my $r ( @{$net} ) {
				next unless ref $r eq 'HASH';
				$bad++ if ($r->{'failed'} // '') ne '' || ($r->{'status'} || 0) >= 400;
				$bytes += ($r->{'bytes'} || 0);
			}
			push @out, 'Network: ' . scalar(@{$net}) . " requests, $bad failed/bad, $bytes bytes transferred";
			my @rows = sort { ($b->{'durationMs'} // 0) <=> ($a->{'durationMs'} // 0) } grep { ref $_ eq 'HASH' } @{$net};
			my $cap = @rows > 12 ? 11 : $#rows;
			push @out, map {
				my $r = $_;
				'  - ' . ($r->{'method'} // '?') . ' ' . ($r->{'status'} || 'ERR')
					. (($r->{'failed'} // '') ne '' ? " ($r->{'failed'})" : '')
					. ' ' . ($r->{'type'} // '')
					. (defined $r->{'durationMs'} ? " $r->{'durationMs'}ms" : '')
					. (defined $r->{'bytes'} ? " $r->{'bytes'}B" : '')
					. ' ' . substr(($r->{'url'} // ''), 0, 300)
			} @rows[0 .. $cap];
			push @out, '  ... ' . (scalar(@rows) - 12) . ' more requests (not shown)' if @rows > 12;
		}
		my $perf = ref $d->{'performance'} eq 'HASH' ? $d->{'performance'} : {};
		my $timing = ref $perf->{'timing'} eq 'HASH' ? $perf->{'timing'} : undef;
		my $metrics = ref $perf->{'metrics'} eq 'HASH' ? $perf->{'metrics'} : {};
		if ($timing || %{$metrics} || $perf->{'resourceCount'}) {
			my @bits;
			if ($timing) {
				push @bits, 'TTFB ' . ($timing->{'ttfbMs'} // 0) . 'ms',
					'DOMContentLoaded ' . ($timing->{'domContentLoadedMs'} // 0) . 'ms',
					'load ' . ($timing->{'loadEventMs'} // 0) . 'ms',
					'transfer ' . ($timing->{'transferBytes'} // 0) . 'B';
			}
			push @bits, 'resources ' . ($perf->{'resourceCount'} // 0) if exists $perf->{'resourceCount'};
			for my $k (qw(JSHeapUsedSize JSHeapTotalSize Nodes Documents LayoutCount RecalcStyleCount ScriptDuration TaskDuration)) {
				push @bits, "$k " . $metrics->{$k} if defined $metrics->{$k};
			}
			my $mem = ref $perf->{'memory'} eq 'HASH' ? $perf->{'memory'} : undef;
			push @bits, 'JS heap used ' . $mem->{'usedBytes'} . 'B' if $mem && $mem->{'usedBytes'};
			push @out, 'Performance: ' . join(' | ', @bits) if @bits;
			my $slow = ref $perf->{'slowestResources'} eq 'ARRAY' ? $perf->{'slowestResources'} : [];
			if (@{$slow}) {
				push @out, 'Slowest resources:';
				my $cap = @{$slow} > 5 ? 4 : $#{$slow};
				push @out, map { '  - ' . ($_->{'durationMs'} // 0) . 'ms ' . ($_->{'transferBytes'} // 0) . 'B ' . substr(($_->{'name'} // ''), 0, 300) } @{$slow}[0 .. $cap];
			}
		}
		my $st = ref $d->{'storage'} eq 'HASH' ? $d->{'storage'} : {};
		push @out, &subs::coding_webui_storage_lines($st) if %{$st};
		return { ok => 1, text => join("\n", @out), image => $p->{'image'} };
	}
	my @out;
	push @out, 'WebUI diagnostics on ' . (length $host ? $host : 'this machine')
		. (length $sig ? " ($sig)" : '');
	my $tail = sub {
		my ($file, $wanted, $grep, $chunk) = @_;
		$chunk ||= 65536;
		return [] unless defined $file && -r $file;
		my $size = -s $file;
		open(my $fh, '<:raw', $file) or return [];
		my $start = $size > $chunk ? $size - $chunk : 0;
		seek($fh, $start, 0);
		my $raw = '';
		{ local $/; $raw = <$fh> // ''; }
		close $fh;
		my @lines = split /\r?\n/, $raw;
		shift @lines if $start > 0 && @lines;
		@lines = grep { /$grep/i } @lines if defined $grep && length $grep;
		return [] unless @lines;
		@lines = @lines[ -$wanted .. -1 ] if @lines > $wanted;
		return \@lines;
	};
	if ($mode eq 'logs') {
		my $lines = (defined $opt->{'lines'} && "$opt->{'lines'}" =~ /^\d+$/) ? $opt->{'lines'} + 0 : 40;
		$lines = 10 if $lines < 10;
		$lines = 200 if $lines > 200;
		my $grep = (defined $opt->{'grep'} && !ref $opt->{'grep'}) ? "$opt->{'grep'}" : '';
		$grep =~ s/^\s+|\s+$//g;
		$grep = substr($grep, 0, 100);
		my $found = 0;
		for my $name ( 'manager.log', 'pty.log' ) {
			my $path = &subs::home("~/$name");
			my $rows = $tail->($path, $lines, length($grep) ? $grep : undef, 131072);
			next unless @{$rows};
			$found++;
			push @out, "--- $name (last " . scalar(@{$rows}) . ' lines' . (length $grep ? " matching /$grep/i" : '') . ') ---';
			push @out, map { substr($_, 0, 500) } @{$rows};
		}
		push @out, 'No readable manager.log or pty.log on this machine.' unless $found;
	} else {
		my $watch = eval { &subs::setting_grabber({ app => 'mail', setting => 'error_watch' }) } // '';
		push @out, 'Error watch: ' . (($watch eq 'on') ? 'on' : 'off (browser fatals are only recorded while it is on)');
		my $rows = eval {
			&subs::db_query("select source, sample, tally, status, coalesce(last_seen, server_time, '') as seen from staged_fixes where source = 'js' order by cast(coalesce(last_seen, server_time, '0') as integer) desc limit 12")->hashes
		} || [];
		if (@{$rows}) {
			push @out, 'Recent browser JS fatals (staged_fixes, source=js): ' . scalar(@{$rows});
			foreach my $row ( @{$rows} ) {
				my $sample = $row->{'sample'} // '';
				$sample =~ s/\s+/ /g;
				$sample = substr($sample, 0, 500);
				push @out, '  - [' . ($row->{'status'} // '?') . ', x' . ($row->{'tally'} // 1) . '] ' . $sample;
			}
		}
		else {
			push @out, 'No browser JS fatals recorded in staged_fixes (source=js).';
		}
		my $term_raw = eval { &subs::setting_grabber({ app => 'terminal', setting => 'errors' }) } // '';
		my $term = length "$term_raw" ? eval { decode_json("$term_raw") } : undef;
		if (ref $term eq 'ARRAY' && @{$term}) {
			my @recent = @{$term}[ (@{$term} > 10 ? scalar(@{$term}) - 10 : 0) .. $#{$term} ];
			push @out, 'Recent Terminal browser error reports (' . scalar(@recent) . ' of ' . scalar(@{$term}) . '):';
			foreach my $e ( @recent ) {
				next unless ref $e eq 'HASH';
				my $msg = $e->{'msg'} // $e->{'message'} // '';
				$msg =~ s/\s+/ /g;
				push @out, '  - ' . ($e->{'code'} // 'browser') . ': ' . substr($msg, 0, 400);
			}
		}
		my $err_re = qr/(?:error|fatal|warn|exception|uncaught|failed|traceback)/i;
		for my $name ( 'manager.log', 'pty.log' ) {
			my $path = &subs::home("~/$name");
			my $lines = $tail->($path, 12, $err_re, 131072);
			next unless @{$lines};
			push @out, "--- $name, recent error-like lines (last " . scalar(@{$lines}) . ') ---';
			push @out, map { substr($_, 0, 400) } @{$lines};
		}
	}
	my $text = join "\n", @out;
	$text = substr($text, 0, 7000) . "\n... [trimmed]" if length($text) > 7000;
	return { ok => 1, text => $text };
}

sub coding_terminal_destructive {
	my ($command) = @_;
	$command = defined $command ? "$command" : '';
	return '' unless length $command;
	foreach my $row ( @CODING_TERMINAL_RISK ) {
		return $row->[1] if $command =~ $row->[0];
	}
	return '';
}

# The audit record keeps what ran, never a secret it carried. Obvious secret
# shapes are masked: a --password/token argument, a KEY=value whose name says
# secret, and a bearer token. The panel shows the same masked text, so the log
# and the person's screen never hold the value.
sub coding_terminal_redact {
	my ($command) = @_;
	my $text = defined $command ? "$command" : '';
	$text =~ s{((?:--?(?:password|passwd|token|secret|api[-_]?key|authorization)\b(?:=|\s+)))("[^"]*"|'[^']*'|\S+)}{$1 . '***'}gie;
	$text =~ s{\b((?:PASSWORD|PASSWD|TOKEN|SECRET|API_KEY|AUTHORIZATION|AWS_SECRET_ACCESS_KEY)\s*=\s*)("[^"]*"|'[^']*'|\S+)}{$1 . '***'}gie;
	$text =~ s{\b(Bearer\s+)[A-Za-z0-9._~+/=-]{8,}}{$1 . '***'}gie;
	return $text;
}

# How many turns a child one parent hands a task to may take, and how many
# children one run may use. A child now gets the parent's own turn-budget shape
# by default: a bounded child that ran out of turns mid-investigation cost more
# than the guardrail saved.
our $coding_child_turns = 60;
our $coding_child_turns_max = 300;

# How much of the live answer the panel keeps while the model is thinking. The
# newest text is the useful part, so the tail is kept and the cut is marked.
our $coding_live_bytes = 4000;

# How many subagents one run may start (the fallback when no setting is
# readable), and how deep one may go. A child is depth 1, so the depth check
# refuses a child that asks for another child.
our $coding_child_max = 30;
# Depth cap for nested subagents: the run's own child is depth 0, a child of a
# child depth 1, and a child at $coding_child_depth may not start another (so
# up to $coding_child_depth + 1 levels of subagents). A tree of nested children
# under one run shares $coding_child_tree_max spawns, so recursion cannot
# multiply model spend without bound.
our $coding_child_depth = 2;
our $coding_child_tree_max = 12;

# A child's live stream is bounded on purpose: one event keeps at most this much
# of a reasoning or answer, the parent shows at most this many one-line steps,
# and one child's event file stops growing at this many bytes. Ten children must
# not be able to make a run snapshot large.
our $coding_child_event_bytes = 1200;
our $coding_child_steps_max = 6;
our $coding_child_event_file_bytes = 200_000;

# One reply may carry several independent read-only actions as
# {"actions":[...]}: they run server-side in that one turn and their answers
# come back together, so a batch of reads costs one model call (and one
# resend of the prompt and history) instead of one call per read. Bounded
# like every other answer the loop hands back: at most this many actions,
# each item trimmed to $coding_batch_item_chars, the whole observation to
# $coding_batch_total_chars. The item cap has to pass a whole typical
# function - probe-edit-3 gave up because batched symbol reads of the pin
# helpers were cut at 2400 chars, before the pin-row text a patch needs
# verbatim - so it sits at a full sub's worth, and the total still bounds
# the turn. Writes never batch: patch has its own multi-hunk form, and
# run/test/say/done/agent stay single actions because they act on the
# tree, the purse or the conversation itself.
our $coding_batch_max = 6;
our $coding_batch_item_chars = 6000;
our $coding_batch_total_chars = 14000;

# The configured cap: Configure -> Plat -> Coding -> Subagents. A missing,
# empty or non-numeric setting falls back to the same thirty, zero turns
# subagents off, and anything above thirty is capped at thirty.
sub coding_child_max_setting {
	my $n = &subs::setting_grabber({ app => 'mail', setting => 'coding_subagents' });
	return $coding_child_max unless defined $n && "$n" =~ /^[0-9]+$/;
	$n = $n + 0;
	return $coding_child_max if $n > $coding_child_max;
	return $n;
}

# The configured turn budget for one child: Configure -> Plat -> Coding ->
# Subagent turns. A missing, empty or non-numeric setting falls back to the
# same sixty; the loop always gets at least one turn and at most three hundred,
# the same shape as the run's own turn budget (coding_run_turn_max).
sub coding_child_turns_setting {
	my $n = &subs::setting_grabber({ app => 'mail', setting => 'coding_child_turns' });
	return $coding_child_turns unless defined $n && "$n" =~ /^[0-9]+$/;
	$n = $n + 0;
	return $coding_child_turns_max if $n > $coding_child_turns_max;
	return 1 if $n < 1;
	return $n;
}

# A commit is the one coding action that writes the repo's history, so it waits
# for a person when review is on. The setting is on unless it was explicitly
# turned off: a missing or empty row means the default, not "off".
sub coding_review_setting {
	my $v = &subs::setting_grabber({ app => 'mail', setting => 'coding_review' });
	return 1 unless defined $v && length "$v";
	$v = "$v";
	$v =~ s/^\s+|\s+$//g;
	return lc($v) eq 'off' ? 0 : 1;
}

# The volatile time/zone line the run puts in the instruction beside its
# history, never in the stable system prompt: a changing line at the head of a
# request makes every provider's prefix cache miss, and the whole conversation
# behind it is re-read at the full rate. The shared Clock helper reads the house
# zone and says stored timestamps are epoch ms, so the model does not borrow the
# box's UTC or the LLM host's zone.
sub coding_time_line {
	return &subs::clock_agent_time_line();
}

# A conversation name keyed the same way every other coding setting keys it.
sub coding_conversation_key {
	my ($conversation) = @_;
	$conversation = '' unless defined $conversation;
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	return length $conversation ? $conversation : 'coding';
}

# The thread's privacy scope: one stable, thread-unique identifier used for its
# sealed placeholder vault. Subagents inherit it through the run options, so
# the same value keeps the same token across the parent, the children and every
# tool call while another thread never shares the map.
sub coding_privacy_scope {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	my $scope = eval { &subs::privacy_scope_for_thread('coding', $name) };
	return $scope if defined $scope && !ref $scope && length $scope;
	require Digest::SHA;
	return substr(Digest::SHA::sha256_hex("jawnos-coding-scope\0" . $name), 0, 32);
}

# The agent id this Coding thread uses on the shared claim board: a run's
# tool shells carry the same value in JAWNOS_AGENT (Manager::coding_execute),
# and the run loop uses it to pick up unread notes on the next observation.
# An inherited JAWNOS_AGENT wins, matching the child-tool convention.
sub coding_claim_agent {
	my ($scope) = @_;
	my $env = $ENV{'JAWNOS_AGENT'};
	return $env if defined $env && length $env;
	$scope = defined $scope && !ref $scope ? "$scope" : '';
	return length $scope ? "coding-agent/$scope" : 'coding-agent';
}

# Read the shared board's messages for unread high-priority or emergency notes
# addressed to this agent (or broadcast to all) and return the compact suffix
# to append to the turn's observation. The cache is per run, so each message
# file is opened once; delivered ids are recorded per agent like the MCP server.
sub coding_claim_messages_note {
	my ($common, $agent, $cache) = @_;
	return '' unless defined $common && length $common && defined $agent && length $agent;
	my $msgs = eval {
		&subs::claim_message_take({
			messages_dir  => &subs::claim_message_messages_dir($common),
			delivered_dir => &subs::claim_message_delivered_dir($common),
			agent         => $agent,
			cache         => $cache,
		});
	};
	return '' unless ref $msgs eq 'ARRAY' && @$msgs;
	return &subs::claim_message_suffix($msgs);
}

# ---- team idle wake --------------------------------------------------------
# An idle house Coding thread addressed by a team assign is woken by queuing a
# NEW observation run that reads its team mailbox and acks (docs/agent-teams.md,
# design note 00000081). The five-second utility tick calls this beside the
# board watcher, so a parked or between-turns worker does not poll and a live
# turn is never interrupted: a run already in flight is skipped (its existing
# piggyback delivers the assign on the next observation), and a thread with no
# model configured is skipped. Each assignment attempt wakes at most once
# (keyed by corr, attempts and worker), so a thread that wakes and never acks
# is not woken in a loop; a requeued attempt or a new assign changes the key.
# A Coding-thread member (agent coding-agent/...) with a thread conversation is
# woken on the machine its coding host resolves to: local here, or forwarded to
# the peer's /manager/agent/host/wake when the conversation's host is remote
# (e.g. the IDE machine dropdown is set to dev).
sub coding_team_wake_tick {
	my (%o) = @_;
	my $common = (defined $o{'common'} && !ref $o{'common'} && length $o{'common'}) ? "$o{'common'}" : '';
	if (!length $common) {
		my ($rc, $root) = eval { &subs::land_queue_git('rev-parse', '--show-toplevel') };
		$root =~ s/\s+$// if defined $root;
		$common = eval { &subs::claim_message_common_dir($root) } // ''
			if $rc == 0 && defined $root && length $root;
	}
	return { ok => 0, error => 'no claim board', woken => 0, skipped => 0 } unless length $common;
	my $teams_dir = eval { &subs::agent_team_teams_dir($common) } // '';
	return { ok => 0, error => 'no team board', woken => 0, skipped => 0 }
		unless defined $teams_dir && length $teams_dir && -d $teams_dir;
	my $now = (defined $o{'now'} && !ref $o{'now'} && "$o{'now'}" =~ /^\d+$/) ? int($o{'now'}) : time();
	my $enqueue = ref $o{'enqueue'} eq 'CODE' ? $o{'enqueue'} : \&coding_run_enqueue;
	my $current = ref $o{'current'} eq 'CODE' ? $o{'current'} : \&coding_run_current;
	my $config  = ref $o{'config'}  eq 'CODE' ? $o{'config'}  : \&coding_conversation_config;
	my $host_for     = ref $o{'host_for'}     eq 'CODE' ? $o{'host_for'}     : \&subs::agent_host_for;
	my $host_default = ref $o{'host_default'} eq 'CODE' ? $o{'host_default'} : \&subs::agent_host_default;
	my $host_resolve = ref $o{'host_resolve'} eq 'CODE' ? $o{'host_resolve'} : \&subs::agent_host_resolve;
	my $forward = ref $o{'forward'} eq 'CODE' ? $o{'forward'} : sub {
		my ($host, $thread, $prompt, $tid, $corr, $worker) = @_;
		return &subs::agent_host_forward($host, 'post', '/manager/agent/host/wake',
			{ conversation => $thread, task => $prompt, team => $tid, corr => $corr, worker => $worker },
			{ connect_timeout => 3, inactivity_timeout => 8, request_timeout => 15 });
	};
	my $msgdir = eval { &subs::agent_team_messages_dir($common) } // '';
	my $record_wake = sub {
		my ($tid, $corr, $worker, $attempts, $key, %f) = @_;
		my $ok = eval {
			&subs::agent_team_with_lock($common, sub {
				my ($fresh) = &subs::agent_team_load($common, $tid);
				return 0 unless ref $fresh eq 'HASH' && ref $fresh->{'assignments'} eq 'HASH';
				my $fa = $fresh->{'assignments'}{$corr};
				return 0 unless ref $fa eq 'HASH' && (($fa->{'state'} // 'queued') eq 'queued');
				return 0 unless (($fa->{'worker'} // '') eq $worker);
				return 0 unless (($fa->{'attempts'} // 1) + 0) == $attempts;
				if ($f{'success'}) {
					$fa->{'wake_key'} = $key;
					$fa->{'last_wake_at'} = $now;
					$fa->{'last_wake_run'} = $f{'run'} if defined $f{'run'} && length $f{'run'};
					$fa->{'last_wake_forward'} = $f{'forward'} if defined $f{'forward'} && length $f{'forward'};
					$fa->{'last_wake_skipped'} = $f{'skipped'} if defined $f{'skipped'} && length $f{'skipped'};
					delete @{$fa}{qw(wake_try_key wake_try_at)};
				}
				else {
					$fa->{'wake_try_key'} = $key;
					$fa->{'wake_try_at'} = $now;
					$fa->{'last_wake_error'} = $f{'error'} if defined $f{'error'} && length $f{'error'};
				}
				$fa->{'updated_at'} = $now;
				&subs::agent_team_save($common, $fresh);
				return 1;
			});
		};
		return $ok ? 1 : 0;
	};
	my (@woken, @skipped);
	opendir(my $dh, $teams_dir)
		or return { ok => 1, woken => 0, skipped => 0, woken_list => [], skipped_list => [] };
	my @names = sort grep { /^[A-Za-z0-9_.-]+\.json$/ } readdir($dh);
	closedir $dh;
	for my $name (@names) {
		my $roster = eval { &subs::agent_team_read_json("$teams_dir/$name") };
		next unless ref $roster eq 'HASH' && ref $roster->{'members'} eq 'HASH' && ref $roster->{'assignments'} eq 'HASH';
		my $tid = $roster->{'id'} // '';
		next unless length $tid;
		for my $corr (sort keys %{ $roster->{'assignments'} }) {
			my $a = $roster->{'assignments'}{$corr};
			next unless ref $a eq 'HASH';
			next unless (($a->{'state'} // 'queued') eq 'queued');
			my $worker = $a->{'worker'} // '';
			next unless defined $worker && length $worker;
			my $member = $roster->{'members'}{$worker};
			next unless ref $member eq 'HASH';
			my $thread = $member->{'thread'} // '';
			next unless length $thread;
			next unless $worker =~ /^coding-agent(?:\/|$)/;
			my $attempts = ($a->{'attempts'} // 1) + 0;
			my $key = join(':', $corr, $attempts, $worker);
			next if defined $a->{'wake_key'} && $a->{'wake_key'} eq $key;
			if (defined $a->{'wake_try_key'} && $a->{'wake_try_key'} eq $key
				&& ($a->{'wake_try_at'} // 0) && ($now - $a->{'wake_try_at'}) < 30) {
				push @skipped, { team => $tid, corr => $corr, worker => $worker, reason => 'retry_wait' };
				next;
			}
			# Which machine owns the conversation's coding host: the IDE machine
			# dropdown (agent_host_for) and, when unset, the house default coding
			# box (agent_host_default, e.g. dev). A roster's 'local' is relative to
			# wherever the thread started, so it never decides. A remote host gets
			# the wake forwarded to its manager; an unknown host is skipped.
			my $ch = eval { $host_for->($thread) };
			$ch = '' unless defined $ch && !ref $ch;
			if (!length $ch) {
				my $mh = $member->{'host'} // '';
				$mh = '' unless defined $mh && !ref $mh;
				$ch = (length $mh && lc($mh) ne 'local') ? $mh : (eval { $host_default->() } // '');
				$ch = '' unless defined $ch && !ref $ch;
			}
			my @res = eval { $host_resolve->($thread, undef, $ch) };
			my $resolved = @res ? $res[0] : 'local';
			my $herr = @res > 2 ? $res[2] : undef;
			if (defined $herr && length $herr) {
				push @skipped, { team => $tid, corr => $corr, worker => $worker, reason => 'unknown_host', host => $ch };
				next;
			}
			my $remote = (defined $resolved && length $resolved && lc($resolved) ne 'local') ? $resolved : '';
			my $from = '';
			my $text = '';
			my $mid = $a->{'message_id'} // '';
			if (length $mid && length $msgdir) {
				my $m = eval { &subs::agent_team_read_json("$msgdir/$mid.json") };
				if (ref $m eq 'HASH') {
					$from = $m->{'from'} // '';
					$text = $m->{'text'} // '';
				}
			}
			$text =~ s/\s+/ /g;
			$text = substr($text, 0, 1200) . '...' if length $text > 1200;
			my $prompt = "Team $tid assignment $corr from " . (length($from) ? $from : 'leader') . ": "
				. (length($text) ? $text : '(see the team mailbox)') . "\n"
				. "You are worker $worker on team $tid. Read the team mailbox and act now: "
				. "agent_teams.pl receive --id $tid --agent $worker --json ; "
				. "ack with --type ack --corr $corr ; do the work in your worktree, "
				. "then post result with the same --corr. "
				. "(Idle-push wake: the assignment is already in your mailbox.)";
			if (length $remote) {
				my $reply = eval { $forward->($remote, $thread, $prompt, $tid, $corr, $worker) };
				my $ferr = $@ ? "$@" : '';
				if (!length $ferr && ref $reply eq 'HASH' && $reply->{'ok'}) {
					my $run = defined $reply->{'run'} && !ref $reply->{'run'} ? "$reply->{'run'}" : '';
					my $pskip = defined $reply->{'skipped'} && !ref $reply->{'skipped'} ? "$reply->{'skipped'}" : '';
					my $saved = $record_wake->($tid, $corr, $worker, $attempts, $key,
						success => 1, run => $run, forward => $remote, skipped => $pskip);
					push @woken, {
						team => $tid, corr => $corr, worker => $worker, thread => $thread,
						run => $run, via => 'forward', forwarded_to => $remote,
						(length $pskip ? (peer_skipped => $pskip) : ()),
						recorded => ($saved ? 1 : 0),
					};
					next;
				}
				my $msg = length $ferr ? $ferr
					: (ref $reply eq 'HASH' ? ($reply->{'error'} // 'the host did not queue the wake') : 'the host did not answer');
				$msg =~ s/\s+/ /g;
				$record_wake->($tid, $corr, $worker, $attempts, $key, success => 0, error => $msg);
				push @skipped, { team => $tid, corr => $corr, worker => $worker, reason => "forward_failed: $msg", host => $remote };
				next;
			}
			my $cur = eval { $current->($thread) } || {};
			my $cstate = ref $cur eq 'HASH' ? ($cur->{'state'} // '') : '';
			if ($cstate eq 'queued' || $cstate eq 'active' || $cstate eq 'thinking'
				|| $cstate eq 'subagents' || $cstate eq 'awaiting_approval') {
				push @skipped, { team => $tid, corr => $corr, worker => $worker, reason => 'in_flight' };
				next;
			}
			my $cfg = eval { $config->($thread) } || {};
			my $model = ref $cfg eq 'HASH' ? ($cfg->{'model'} // '') : '';
			if (!length $model) {
				push @skipped, { team => $tid, corr => $corr, worker => $worker, reason => 'no_model' };
				next;
			}
			my $run = eval { $enqueue->($prompt, $thread, undef, '') };
			my $erre = $@ ? "$@" : '';
			if (length $erre) {
				$erre =~ s/\s+/ /g;
				$record_wake->($tid, $corr, $worker, $attempts, $key, success => 0, error => $erre);
				push @skipped, { team => $tid, corr => $corr, worker => $worker, reason => "enqueue_failed: $erre" };
				next;
			}
			next unless defined $run && length $run;
			my $saved = $record_wake->($tid, $corr, $worker, $attempts, $key, success => 1, run => $run);
			push @woken, { team => $tid, corr => $corr, worker => $worker, thread => $thread, run => $run, via => 'local', recorded => ($saved ? 1 : 0) };
		}
	}
	return { ok => 1, woken => scalar(@woken), skipped => scalar(@skipped),
		forwarded => scalar(grep { ($_->{'via'} // '') eq 'forward' } @woken),
		woken_list => \@woken, skipped_list => \@skipped };
}

# One conversation's model, thinking and host choices. A conversation that never
# chose any of them answers with the house's coding role, so an old thread keeps
# behaving as it did and only a deliberate choice departs from the default.
# `thinking` is the explicit on/off switch; `thinking_level` is the rung the
# switch uses ('' means the model's own default, and the run asks for `high` when
# the switch is on but no rung was chosen).
# Normalise a thinking rung without reaching into Ai2: this module's config
# helper is called by tests that load only it, and `none` means "send no level".
sub coding_thinking_level {
	my ($v) = @_;
	return '' unless defined $v && length $v;
	return $v if $v =~ /^(?:low|high|max)$/;
	return '';
}

# The folder a conversation works in. The default is this tree, so every old
# thread keeps behaving as it did. A path is expanded, resolved and required to
# exist; a missing or bad value falls back to the default rather than letting a
# run loose in the wrong place.
# A conversation's setting is one value for the house. The per-device row is the
# fallback for a choice made before the value was shared. `defined` matters: an
# explicit empty value (the person chose "Default" or cleared the folder) is a
# real answer and must not fall through to an older per-device row.
sub coding_conv_setting {
	my ($prefix, $name) = @_;
	my $house = &subs::setting_grabber({
		app => '__president', setting => $prefix . $name, device => 'all',
	});
	return $house if defined $house;
	return &subs::setting_grabber({ app => '__president', setting => $prefix . $name });
}

sub coding_conversation_folder {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	my $default = &subs::home('~/jawnos');
	my $chosen = &coding_conv_setting('coding_folder_', $name);
	return $default unless defined $chosen && length $chosen;
	my $path = &subs::home($chosen);
	my $abs = eval { Cwd::abs_path($path) };
	return (defined $abs && length $abs && -d $abs) ? $abs : $default;
}

# A folder the pane may choose: absolute after expansion, resolved, and a real
# directory. '' clears the choice back to the default. Returns the stored folder
# or '' when the path is not usable, so the caller can say why.
sub coding_conversation_folder_set {
	my ($conversation, $folder) = @_;
	my $name = &coding_conversation_key($conversation);
	$folder = '' unless defined $folder;
	$folder =~ s/^\s+|\s+$//g;
	unless (length $folder) {
		# An empty house row is the explicit "default", and it must win over an
		# older per-device row.
		&subs::setting_setter({ app => '__president', setting => 'coding_folder_' . $name, value => '', device => 'all' });
		return &coding_conversation_folder($name);
	}
	$folder = &subs::home($folder);
	my $abs = eval { Cwd::abs_path($folder) };
	return '' unless defined $abs && length $abs && -d $abs;
	&subs::setting_setter({ app => '__president', setting => 'coding_folder_' . $name, value => $abs, device => 'all' });
	return $abs;
}

# ---- the project registry ---------------------------------------------------
# A project is a folder the IDE and its agents can work in on purpose: a name,
# where it lives, the ref its worktrees branch from, and which instruction pack
# a run there follows (the house's own, or the project's plain one). One house
# setting holds the saved list. The misc *_location rows the IDE used to borrow
# as roots import as plain projects, so nothing already configured stops
# appearing in the files side or the agent's folder picker.

sub coding_project_default {
	return { name => 'jawnos', label => 'jawnos', path => &subs::home('~/jawnos'),
		base_ref => 'origin/working', kind => 'jawnos', test_command => '' };
}

sub coding_project_saved_list {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_projects', device => 'all' }) };
	$raw = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_projects' }) }
		unless defined $raw && length $raw;
	my $saved = (defined $raw && length $raw) ? eval { decode_json($raw) } : undef;
	return (ref $saved eq 'ARRAY') ? $saved : [];
}

sub coding_project_list {
	my @out;
	my %seen;
	my $push = sub {
		my ($rec) = @_;
		return unless ref $rec eq 'HASH' && defined $rec->{'path'} && length $rec->{'path'};
		my $path = &subs::home($rec->{'path'});
		return if $seen{$path}++;
		my $base = $rec->{'base_ref'} || '';
		$base = 'HEAD' unless $base =~ /^[A-Za-z0-9][A-Za-z0-9._\/-]*$/;
		push @out, {
			name         => ($rec->{'name'} || ''),
			label        => (length($rec->{'label'} || '') ? $rec->{'label'} : ($rec->{'name'} || $path)),
			path         => $path,
			base_ref     => $base,
			kind         => ($rec->{'kind'} || '') eq 'jawnos' ? 'jawnos' : 'plain',
			test_command => ($rec->{'test_command'} || ''),
		};
	};
	$push->(&coding_project_default());
	$push->($_) for @{&coding_project_saved_list()};
	# Legacy roots: every configured *_location folder is a plain project too.
	my $misc = eval { &subs::misc_setting_list() } || {};
	my $device = eval { &subs::device_setter() } || '';
	my $rows = (ref $misc eq 'HASH' && ref $misc->{$device} eq 'HASH') ? $misc->{$device} : {};
	foreach my $key (sort keys %{$rows}) {
		next unless $key =~ /_location$/;
		my $path = $rows->{$key};
		next unless defined $path && length $path;
		my $name = $key;
		$name =~ s/_location$//;
		$push->({ name => $name, label => &subs::format_name($name), path => $path,
			base_ref => 'HEAD', kind => 'plain' });
	}
	return \@out;
}

# Add or replace one saved project. Returns the record as listed, or '' when
# the name or the folder will not do (the folder must exist, as the picker
# promises only folders a run can really work in).
sub coding_project_save {
	my ($rec) = @_;
	return '' unless ref $rec eq 'HASH';
	my $name = lc($rec->{'name'} || '');
	$name =~ s/[^a-z0-9_-]/-/g;
	$name =~ s/^-+//;
	$name =~ s/-+$//;
	return '' unless length $name;
	return '' if $name eq 'jawnos';
	my $abs = eval { Cwd::abs_path(&subs::home($rec->{'path'} || '')) };
	return '' unless defined $abs && length $abs && -d $abs;
	my $label = $rec->{'label'} || '';
	$label =~ s/^\s+|\s+$//g;
	$label = substr($label, 0, 60);
	my $base = $rec->{'base_ref'} || '';
	$base =~ s/^\s+|\s+$//g;
	$base = 'HEAD' unless $base =~ /^[A-Za-z0-9][A-Za-z0-9._\/-]*$/;
	my $test = $rec->{'test_command'} || '';
	$test =~ s/^\s+|\s+$//g;
	my $clean = {
		name => $name, label => (length $label ? $label : $name), path => $abs,
		base_ref => $base, kind => ($rec->{'kind'} || '') eq 'jawnos' ? 'jawnos' : 'plain',
		test_command => substr($test, 0, 200),
	};
	my $saved = [ grep { ($_->{'name'} || '') ne $name } @{&coding_project_saved_list()} ];
	push @{$saved}, $clean;
	&subs::setting_setter({ app => '__president', setting => 'coding_projects',
		value => encode_json($saved), device => 'all' });
	return $clean;
}

sub coding_project_remove {
	my ($name) = @_;
	$name = lc($name || '');
	return 0 unless length $name && $name ne 'jawnos';
	my $saved = &coding_project_saved_list();
	my $kept = [ grep { ($_->{'name'} || '') ne $name } @{$saved} ];
	return 0 if scalar @{$kept} == scalar @{$saved};
	&subs::setting_setter({ app => '__president', setting => 'coding_projects',
		value => encode_json($kept), device => 'all' });
	return 1;
}

# Mirror a project folder to the house devices: the same home-relative base
# on every device, registered with each peer and given its first collect
# pass - the Folders app's CloudSync start, minus its dialog. Only a folder
# inside home can sync (the base is how a peer names the same place).
sub coding_project_cloudsync_register {
	my ($path) = @_;
	$path = &subs::home($path || '');
	$path =~ s{/+$}{} unless $path eq '/';
	return { ok => 0, error => 'folder is not there' } unless -d $path;
	my $base = eval { &subs::cloud_sync_base_for($path) } // '';
	return { ok => 0, error => 'only a folder inside your home can sync' }
		unless length $base;
	my $totals = eval { &subs::cloud_sync_totals($path) } || {};
	my $rows = eval { &subs::cloud_sync_space_rows($base, $totals->{'bytes'} // 0) } || [];
	my (@chosen, @refused);
	foreach my $row (@{$rows}) {
		next unless ref $row eq 'HASH';
		if ($row->{'ok'}) {
			push @chosen, { uuid => $row->{'uuid'}, signatorial => $row->{'signatorial'},
				hostname => $row->{'hostname'} };
		}
		else {
			push @refused, ($row->{'hostname'} || 'a device') . ': ' . ($row->{'error'} || 'no room');
		}
	}
	return { ok => 0, error => 'no device can take it (' . join('; ', @refused) . ')' }
		unless @chosen;
	&subs::cloud_sync_registrations_modify(sub {
		my $list = shift;
		my @keep = grep { (($_->{'path'} || '') ne $path) } @{$list};
		push @keep, { path => $path, base => $base, devices => \@chosen,
			added => &subs::rightNow(), starting => &subs::rightNow() };
		@{$list} = @keep;
		return 1;
	});
	my @members = (eval { &subs::cloud_sync_self_row() } || {},
		map { { uuid => $_->{'uuid'}, signatorial => $_->{'signatorial'}, hostname => $_->{'hostname'} } } @chosen);
	my @errors = @refused;
	foreach my $device (@chosen) {
		my $reg = eval { &subs::cloud_sync_register_peer($device, $base, \@members) } || {};
		push @errors, ($device->{'hostname'} || 'a device') . ': ' . ($reg->{'error'} || 'the device did not register the folder')
			if $reg->{'error'};
	}
	my $job_id = eval { &subs::minion_grabber()->enqueue(cloud_sync => [ {
		path => $path, base => $base, devices => \@chosen, collect => 1,
	} ] => { retries => 1 }) };
	&subs::cloud_sync_registrations_modify(sub {
		my $list = shift;
		foreach my $row (@{$list}) {
			next unless (($row->{'path'} || '') eq $path);
			$row->{'job'} = $job_id;
			delete $row->{'starting'};
		}
		return 1;
	});
	return { ok => 1, base => $base,
		devices => [ map { $_->{'hostname'} } @chosen ], errors => \@errors };
}

# Delete a conversation wherever it lives: on the peer that owns it when it
# is remote (forwarded, with the gateway's peer-list memo busted so the row
# cannot resurrect on the next refresh), else here. An unknown host is an
# error the caller surfaces, never a silent local delete that changes
# nothing the rail shows. Returns (ok, error).
sub coding_conversation_delete {
	my ($kind, $name, $explicit_host) = @_;
	$kind = ($kind // '') eq 'coding' ? 'coding' : 'guide';
	$name = $name // '';
	$name =~ s/[^A-Za-z0-9_-]//g;
	return (0, 'no such conversation') unless length $name;
	my ($host, $rm, $host_err) = &subs::agent_host_resolve($name, undef, $explicit_host);
	if ($kind eq 'coding' && $host ne 'local' && $rm) {
		my $reply = &subs::agent_host_forward($host, 'post', '/manager/agent/host/delete', { kind => $kind, name => $name });
		&subs::agent_host_agents_forget($host) if ref $reply eq 'HASH' && $reply->{'ok'};
		return (0, ($reply->{'error'} // 'the host did not delete it'))
			unless ref $reply eq 'HASH' && $reply->{'ok'};
		return (1, '');
	}
	return (0, $host_err) if length($host_err // '');
	&coding_conversation_delete_local($kind, $name);
	&subs::agent_host_agents_forget($host);
	return (1, '');
}

sub coding_conversation_delete_local {
	my ($kind, $name) = @_;
	&subs::setting_setter({ app => '__president', setting => ($kind eq 'coding' ? 'coding_conversation_' : 'guide_conversation_') . $name, value => encode_json([]) });
	# The registry row goes first: a hiccup in the settings cleanup below must
	# never strand the thread in the rail (deleted untitled threads lingered).
	&Manager::agent_registry_forget($kind, $name);
	eval {
		# The conversation is gone, so its per-conversation choices must not haunt a
		# future thread that happens to reuse the name.
		foreach my $key (qw(model thinking thinking_level folder access auto_approve)) {
			&subs::setting_deleter({ app => '__president', setting => 'coding_' . $key . '_' . $name })
				if $kind eq 'coding';
		}
		&subs::setting_deleter({ app => '__president', setting => 'coding_archived_' . $name, device => 'all' }) if $kind eq 'coding';
		&subs::setting_deleter({ app => '__president', setting => 'agent_host_' . $name }) if $kind eq 'coding';
		# A conversation deleted starts fresh if the name is ever used again; spend
		# from the deleted thread stays in the ledger but is not the new one's.
		&subs::coding_conversation_epoch_bump($name) if $kind eq 'coding';
		&subs::agent_store_window_forget($name) if $kind eq 'coding';
	};
	return 1;
}

# The project a folder belongs to: the longest registered path it sits in or
# under, so a subfolder of a project still picks that project up. Undef when
# the folder is in no project (the run then treats it as plain, in place).
sub coding_project_for_path {
	my ($folder) = @_;
	my $abs = eval { Cwd::abs_path(&subs::home($folder || '')) };
	$abs = &subs::home($folder || '') unless defined $abs && length $abs;
	return undef unless length $abs;
	my $best;
	foreach my $rec (@{&coding_project_list()}) {
		my $path = $rec->{'path'};
		next unless $abs eq $path || index($abs, "$path/") == 0;
		$best = $rec if !$best || length($path) > length($best->{'path'});
	}
	return $best;
}

# Whether a model reasons before it answers. This mirrors Ai2's test by name,
# kept local so reading a conversation's settings never lazy-loads the transport
# module (a unit test may have localized the model call it replaces).
sub coding_model_thinks {
	my ($model) = @_;
	return 0 unless defined $model && length $model;
	if ($model =~ /^custom_[a-z0-9_]+:/) {
		my $spec = eval { &subs::ai_custom_model_spec($model) };
		if (ref $spec eq 'HASH') {
			my $eff = $spec->{'reasoning_effort'};
			return 1 if defined $eff && !ref $eff && $eff =~ /\S/ && $eff !~ /^(?:none|off|false|0)$/i;
			my $c = ref $spec->{'capabilities'} eq 'HASH' ? $spec->{'capabilities'} : {};
			return 1 if $c->{'interleaved_reasoning'} || $c->{'reasoning'};
		}
	}
	my $v = lc $model;
	$v =~ s/^\@cf\///;
	$v =~ s/^ollama_cloud://;
	foreach my $p (qw(openai anthropic google xai mistral cohere groq openrouter deepseek opencode alibaba alibaba_subscription)) {
		if ($v =~ /^\Q$p\E:(.*)$/) { $v = $1; last; }
	}
	$v =~ s/^custom_[a-z0-9_]+://;
	return 1 if $v =~ /(?:^|[-_.\/])(?:o1|o3|o4|gpt-5|qwq|qwen[34]|glm|kimi|minimax|magistral|gpt-oss|deepseek-(?:r1|reasoner|v4-pro|v4(?:\.\d+)?-flash|flash)|reason|thinking)(?:$|[-_.:\/])/;
	return 1 if $v =~ /^claude/ && $v =~ /(?:3[.-]7|[4-9])/;
	return 1 if $v =~ /^(?:gemini-(?:2\.5|3)|grok-(?:3|4))/;
	return 0;
}

# The role's thinking rung with this device's off switch applied, read straight
# from settings for the same reason as coding_model_thinks.
sub coding_role_thinking_effective {
	my $level = &subs::setting_grabber({ app => 'mail', setting => 'coding_assistant_thinking' });
	$level = &subs::setting_grabber({ app => 'mail', setting => 'coding_thinking' })
		unless defined $level && length $level;
	$level = '' unless defined $level;
	my $switch = &subs::setting_grabber({ app => 'misc', setting => 'thinking_off' });
	foreach my $off ( split /[,\s]+/, ($switch // '') ) {
		return '' if length $off && $off eq 'coding_assistant';
	}
	return '' if ((&subs::setting_grabber({ app => 'mail', setting => 'coding_thinking_off' }) // '') eq 'off');
	return &coding_thinking_level($level);
}

# The IDE defaults a new conversation starts from: the layer between a
# conversation's own choices and the house mail settings, so the person picks
# model/thinking/auto-approve once here instead of in every new thread. ''
# means unset at each key. Read like coding_conv_setting (the house-wide row
# first, defined wins even when empty, then the per-device row), but eval-safe:
# a settings hiccup reads as unset rather than dying on a config read.
sub coding_defaults_get {
	my $read = sub {
		my ($key) = @_;
		my $v = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_default_' . $key, device => 'all' }) };
		return "$v" if defined $v && !ref $v;
		my $fallback = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_default_' . $key }) };
		return (defined $fallback && !ref $fallback) ? "$fallback" : '';
	};
	return {
		model          => $read->('model'),
		thinking       => $read->('thinking'),
		thinking_level => $read->('thinking_level'),
		access         => $read->('access'),
		auto_approve   => $read->('auto_approve'),
	};
}

# Store only the default keys the caller names, sanitised exactly as
# coding_conversation_config_set sanitises a conversation's own choices, except
# thinking/auto_approve keep '' for anything but the deliberate on/off words so
# clearing a default really unsets it. Bad input never dies: a non-hash just
# reads the current defaults back.
sub coding_defaults_set {
	my ($set) = @_;
	return &coding_defaults_get() unless ref $set eq 'HASH';
	if (exists $set->{'model'}) {
		my $model = (defined $set->{'model'} && !ref $set->{'model'}) ? "$set->{'model'}" : '';
		$model =~ s/[\x00-\x1f\x7f]//g;
		$model =~ s/^\s+|\s+$//g;
		&subs::setting_setter({ app => '__president', setting => 'coding_default_model', value => $model, device => 'all' });
	}
	if (exists $set->{'thinking'}) {
		my $word = (defined $set->{'thinking'} && !ref $set->{'thinking'}) ? lc("$set->{'thinking'}") : '';
		my $thinking = ($word eq 'on') ? 'on' : (($word eq 'off') ? 'off' : '');
		&subs::setting_setter({ app => '__president', setting => 'coding_default_thinking', value => $thinking, device => 'all' });
	}
	if (exists $set->{'thinking_level'}) {
		my $raw = (defined $set->{'thinking_level'} && !ref $set->{'thinking_level'}) ? $set->{'thinking_level'} : '';
		my $level = &coding_thinking_level($raw);
		&subs::setting_setter({ app => '__president', setting => 'coding_default_thinking_level', value => $level, device => 'all' });
	}
	if (exists $set->{'access'}) {
		my $word = (defined $set->{'access'} && !ref $set->{'access'}) ? lc("$set->{'access'}") : '';
		my $access = ($word =~ /^(?:off|guard|sandbox)$/) ? $word : '';
		&subs::setting_setter({ app => '__president', setting => 'coding_default_access', value => $access, device => 'all' });
	}
	if (exists $set->{'auto_approve'}) {
		my $word = (defined $set->{'auto_approve'} && !ref $set->{'auto_approve'}) ? lc("$set->{'auto_approve'}") : '';
		my $auto = ($word eq 'on') ? 'on' : (($word eq 'off') ? 'off' : '');
		&subs::setting_setter({ app => '__president', setting => 'coding_default_auto_approve', value => $auto, device => 'all' });
	}
	return &coding_defaults_get();
}

sub coding_conversation_config {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	# Fetched once for the whole config: model, thinking switch, level and
	# auto-approve all layer per-conversation > these defaults > house mail.
	my $defaults = &coding_defaults_get();
	my $house_model = &subs::setting_grabber({ app => 'mail', setting => 'coding_assistant' });
	$house_model = &subs::setting_grabber({ app => 'mail', setting => 'help_assistant' })
		unless defined $house_model && length $house_model;
	my $house_char = &subs::setting_grabber({ app => 'mail', setting => 'coding_assistant_character' });
	if (defined $house_char && !ref $house_char && length $house_char) {
		my $bind = eval { &subs::agent_peasant_resolve_model($house_char, role => 'coding_assistant') };
		$house_model = $bind->{'model'} if ref $bind eq 'HASH' && defined $bind->{'model'} && length $bind->{'model'};
	}
	my $house_fallback = &subs::setting_grabber({ app => 'mail', setting => 'coding_assistant_fallback' });
	my $chosen = &coding_conv_setting('coding_model_', $name);
	my $model = (defined $chosen && length $chosen) ? $chosen
		: (length($defaults->{'model'} // '') ? $defaults->{'model'} : ($house_model // ''));
	my $house_level = &coding_role_thinking_effective();
	my $chosen_think = &coding_conv_setting('coding_thinking_', $name);
	my $chosen_level = &coding_conv_setting('coding_thinking_level_', $name);
	my $level = defined $chosen_level
		? &coding_thinking_level($chosen_level)
		: (length($defaults->{'thinking_level'} // '')
			? &coding_thinking_level($defaults->{'thinking_level'})
			: &coding_thinking_level($house_level));
	my $thinking;
	if (defined $chosen_think && length $chosen_think) {
		$thinking = (lc($chosen_think) eq 'on') ? 'on' : 'off';
	}
	elsif (defined $defaults->{'thinking'} && lc($defaults->{'thinking'}) eq 'on') {
		$thinking = 'on';
	}
	elsif (defined $defaults->{'thinking'} && lc($defaults->{'thinking'}) eq 'off') {
		$thinking = 'off';
	}
	else {
		$thinking = length($house_level // '') ? 'on' : 'off';
	}
	my $house_host = &subs::agent_host_for($name);
	return {
		conversation  => $name,
		model         => $model,
		fallback      => ($house_fallback // ''),
		thinking      => $thinking,
		thinking_level => $level,
		thinks        => (&coding_model_thinks($model) ? 1 : 0),
		house_model   => ($house_model // ''),
		house_thinking => (length($house_level // '') ? 'on' : 'off'),
		house_thinking_level => &coding_thinking_level($house_level),
		host          => $house_host,
		folder        => &coding_conversation_folder($name),
		access        => &coding_conversation_access($name),
		auto_approve  => (&coding_conversation_auto_approve($name, $defaults) ? 'on' : 'off'),
	};
}

# How much of the machine this conversation's runs may touch. `sandbox` is the
# only mode until the person deliberately turns it off per thread: the agent has
# the repo tools and no shell. `off` adds the terminal verb, and a command that
# could destroy something is still staged for the person's yes. One value for
# the house, like the model, so a thread picked up on the phone carries the same
# access as the laptop that started it.
sub coding_conversation_access {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	# Three levels: off (a shell, no guard), guard (a shell, a destructive
	# command waits for a yes - the OpenCode/Zed kind) and sandbox (the repo
	# tools only). A conversation that chose before guard existed stored `off`,
	# which then meant the guarded shell; read that as guard so nobody is
	# quietly unguarded, and write the new choice under its own key.
	my $chosen = &coding_conv_setting('coding_access_v2_', $name);
	if (!defined $chosen || !length $chosen) {
		my $legacy = &coding_conv_setting('coding_access_', $name);
		$legacy = (defined $legacy && !ref $legacy) ? lc("$legacy") : '';
		if (length $legacy) {
			$chosen = $legacy eq 'off' ? 'guard' : 'sandbox';
		}
		else {
			# No choice of its own: the IDE default access layer, then sandbox.
			my $default = &coding_defaults_get()->{'access'};
			$default = (defined $default && !ref $default) ? lc("$default") : '';
			$chosen = $default;
		}
	}
	$chosen = lc("$chosen");
	return ($chosen eq 'off' || $chosen eq 'guard') ? $chosen : 'sandbox';
}

# Whether this thread answers yes itself: a commit goes ahead without the
# review pause, a guarded destructive command runs without waiting, and the
# commit+land path may pass --allow-dirty (the primary's uncommitted work is
# left for promotion, never swept in). Off unless the thread chose it in its
# Configure row, or the IDE default (see coding_defaults_get) is on and the
# thread chose nothing; no row at either layer is off, never silently on. The
# optional second argument lets coding_conversation_config pass the defaults
# it already fetched, so a config read fetches them once.
sub coding_conversation_auto_approve {
	my ($conversation, $defaults) = @_;
	my $name = &coding_conversation_key($conversation);
	my $chosen = &coding_conv_setting('coding_auto_approve_', $name);
	if (defined $chosen && !ref $chosen && length $chosen) {
		return (lc("$chosen") eq 'on') ? 1 : 0;
	}
	$defaults = &coding_defaults_get() unless ref $defaults eq 'HASH';
	my $fallback = $defaults->{'auto_approve'};
	return (defined $fallback && !ref $fallback && lc("$fallback") eq 'on') ? 1 : 0;
}

# What the task is asking for, in two phases: `read` is an investigation or a
# question, `write` is a change. The phase picks the tool list: a read-only run
# is not offered write, patch, agent, bump, commit or learn, so the prompt never
# names a tool it may not use (and the prefix is smaller). A task that names any
# change verb is a write task even when it also says "check".
our @CODING_WRITE_WORDS = qw(fix change add remove rename update implement build make write patch commit ship land refactor move delete create bump repair set install enable disable revert correct replace);
our @CODING_READ_WORDS = qw(where what which who when why how explain tell show list find locate read review audit assess evaluate compare explore understand clarify investigate summarise summarize describe check inspect look search trace verify);

sub coding_task_phase {
	my ($task, $prev_phase) = @_;
	$task = (defined $task && !ref $task) ? "$task" : '';
	$prev_phase = (defined $prev_phase && !ref $prev_phase) ? "$prev_phase" : '';
	my $word = qr/\b(?:${\ join('|', @CODING_WRITE_WORDS)})\b/i;
	return 'write' if $task =~ $word;
	my $ask = qr/\b(?:${\ join('|', @CODING_READ_WORDS)})\b/i;
	return 'read' if $task =~ $ask;
	return 'read' if $task =~ /\?\s*$/;
	# A terse follow-up ("can you build it?" is a write word, but "go ahead" is
	# neither) inherits this thread's last phase instead of flipping a write
	# thread to read-only; a first ask with no keywords keeps the write default.
	return 'write' if $prev_phase eq 'write';
	return 'read' if $prev_phase eq 'read';
	return 'write';
}

# The verbs a phase offers, in the order the prompt has always listed them.
# Read runs keep every investigation and check tool; the write and ship set
# appears only when the task asks for a change. `terminal` is off-access only.
our @CODING_VERB_ORDER = qw(list read grep git tests_for test locate help sql web_search web_fetch semantic write patch run terminal screen webui agent bump commit learn job team say done);
our @CODING_READ_VERBS = qw(list read grep git tests_for test locate help semantic run job team say done);
our @CODING_WRITE_VERBS = qw(write patch agent bump commit learn);

sub coding_tool_offers {
	my ($access, $phase) = @_;
	$access = (defined $access && $access =~ /^(?:off|guard)$/) ? $access : 'sandbox';
	$phase = (defined $phase && $phase eq 'read') ? 'read' : 'write';
	my %offer = map { $_ => 1 } @CODING_READ_VERBS;
	if ($phase eq 'write') { $offer{$_} = 1 for @CODING_WRITE_VERBS; }
	$offer{'terminal'} = 1 if $access eq 'off' || $access eq 'guard';
	$offer{'screen'} = 1 if $access eq 'off' || $access eq 'guard';
	$offer{'webui'} = 1 if $access eq 'off' || $access eq 'guard';
	$offer{'sql'} = 1 if $access eq 'off' || $access eq 'guard';
	$offer{'web_search'} = 1 if $access eq 'off' || $access eq 'guard';
	$offer{'web_fetch'} = 1 if $access eq 'off' || $access eq 'guard';
	return \%offer;
}

sub coding_tool_offered {
	my ($verb, $access, $phase) = @_;
	return 0 unless defined $verb && length $verb;
	my $offer = &coding_tool_offers($access, $phase);
	return $offer->{$verb} ? 1 : 0;
}

# The offered verbs, in the prompt's own order, for a refusal to name.
sub coding_tool_order {
	my ($offer) = @_;
	$offer = {} unless ref $offer eq 'HASH';
	my @order = grep { $offer->{$_} } @CODING_VERB_ORDER;
	my %seen = map { $_ => 1 } @order;
	push @order, sort grep { $offer->{$_} && !$seen{$_} } keys %{$offer};
	return @order;
}

# The one-line hard stop a run gets when it keeps naming a tool it was not
# offered. It is the run's final answer, not another observation.
sub coding_tool_stop_text {
	my ($verb) = @_;
	$verb = 'that tool' unless defined $verb && length $verb;
	return "I stopped: $verb is not available in this conversation's access mode and phase, so I cannot do that here. Tell me to change the task (a fix is a write task) or turn Access to Off if a shell is needed.";
}

# A tool the run must not use. The refusal is terminal for the step - it names
# the tools that may be used and tells the model not to resend it - because a
# soft refusal is what produced the retry loop.
sub coding_tool_refusal_text {
	my ($verb, $access, $phase, $offer) = @_;
	$offer = &coding_tool_offers($access, $phase) unless ref $offer eq 'HASH';
	my $mode = (defined $access && $access eq 'off') ? 'Off' : 'Sandbox';
	my $when = (defined $phase && $phase eq 'read') ? 'read-only' : 'write';
	my $allowed = join(', ', &coding_tool_order($offer));
	return "STOP: $verb is not offered in this run ($mode access, $when task). You may use only: $allowed. "
		. "Do not send $verb again in this run; continue with one of those tools, or reply with done and say what you cannot do.";
}

# Check one action (or a whole actions-batch) against the offered set. Returns
# (ok, verb, refusal_text); a batch is refused whole when any item is unoffered.
sub coding_tool_gate {
	my ($action, $access, $phase) = @_;
	return (1, '', '') unless ref $action eq 'HASH';
	my $offer = &coding_tool_offers($access, $phase);
	my @verbs;
	if (ref $action->{'actions'} eq 'ARRAY') {
		push @verbs, map { ref $_ eq 'HASH' ? ($_->{'action'} // '') : '' } @{ $action->{'actions'} };
	}
	else {
		push @verbs, ($action->{'action'} // '');
	}
	my @bad = grep { length && !$offer->{$_} } @verbs;
	return (1, '', '') unless @bad;
	my $verb = $bad[0];
	return (0, $verb, &coding_tool_refusal_text($verb, $access, $phase, $offer));
}

# Count a refused verb for the run. The second refusal of one verb is the stop:
# the agent would otherwise keep asking for the same off-limits tool.
sub coding_tool_gate_record {
	my ($seen, $verb) = @_;
	return 0 unless ref $seen eq 'HASH' && defined $verb && length $verb;
	$seen->{$verb} = ($seen->{$verb} // 0) + 1;
	return $seen->{$verb} >= 2 ? 1 : 0;
}

# The paths a conversation worktree already has modified or untracked when a
# run starts. `git status --porcelain -z` is NUL-separated; a rename carries the
# new path first and the old path as the next entry, which is skipped.
sub coding_status_paths {
	my ($out) = @_;
	my %paths;
	my @entries = split /\0/, (defined $out ? "$out" : '');
	for (my $i = 0; $i < @entries; $i++) {
		my $entry = $entries[$i];
		next unless length $entry >= 4;
		my $xy = substr($entry, 0, 2);
		my $path = substr($entry, 3);
		$i++ if $xy =~ /[RC]/ && $i + 1 < @entries;
		$paths{$path} = 1 if length $path;
	}
	return \%paths;
}

# A resumed conversation inherits the previous run's uncommitted work. The
# commit action stages only the files the run touched, so without this the
# branch is left half-committed and the queue refuses it. Only a linked
# worktree (its .git is a file) seeds: the primary checkout and a person's own
# git repo keep their work-in-progress out of a commit.
sub coding_worktree_touched {
	my ($repo) = @_;
	return {} unless defined $repo && length $repo && -d $repo;
	# Quote first, then interpolate the variable: t/185 rejects a function call
	# written inside backticks, and the plain variable keeps the command readable.
	my $quoted = &coding_shell_quote($repo);
	my $out = `cd $quoted && git status --porcelain -z 2>/dev/null`;
	return &coding_status_paths($out);
}

# A compile check of a module that `use`s a sibling needs -Ilib, and the run
# tool refuses the flag when the model adds it. Add it here for a plain
# `perl -c <file>`; an explicit -I from the model is left alone.
sub coding_run_command {
	my ($cmd) = @_;
	$cmd = defined $cmd ? "$cmd" : '';
	$cmd =~ s/^\s+|\s+$//g;
	if ($cmd =~ /^perl\s+(?:-I\S+\s+)*-c\s+(?:-I\S+\s+)*\S+$/) {
		$cmd =~ s/^perl\s+/perl -Ilib / unless $cmd =~ /^perl\s+-I/ || $cmd =~ /\s-I\S+/;
	}
	return $cmd;
}

# A `run` command that missed its whitelist is the same loop in another shape:
# the executor's soft refusal invites a resend. Turn it into the hard text and
# let the caller count it.
sub coding_tool_run_refusal {
	my ($obs) = @_;
	$obs = defined $obs ? "$obs" : '';
	return '' unless $obs =~ /^refused:/;
	my $why = $obs;
	$why =~ s/^refused:\s*//;
	return 'STOP: that run command is not allowed here (' . $why . '). The only shapes are '
		. 'perl -c <file> (the executor adds -Ilib), perl scripts/<file>, prove, and a read-only git command '
		. '(status, diff, log, show, rev-parse, branch, remote -v). Do not resend it; '
		. 'pick an allowed shape or reply with done.';
}

# The level the next turn actually carries: nothing when thinking is off or the
# model cannot reason, the chosen rung when there is one, and `high` when the
# switch was turned on without choosing a rung (a bare `on` has to become a
# concrete effort, or a reasoning model is left to its own default).
sub coding_conversation_thinking {
	my ($config) = @_;
	return '' unless ref $config eq 'HASH';
	return '' unless ($config->{'thinking'} // '') eq 'on';
	return '' unless $config->{'thinks'};
	my $level = &coding_thinking_level($config->{'thinking_level'});
	return length $level ? $level : 'high';
}

# The thinking level for one turn, not the whole run. A survey-continuation
# turn only has to emit the next read batch, and the plan it is following
# already rides in the window as the previous turn's NOTE digest, so paying
# the configured high/max effort there mostly buys reasoning that is then
# discarded except for that one line. Keep the full level for the first turn
# (planning the survey is a decision), at the survey soft limit (write now
# or stop is a decision), and after any turn that was not a pure look (a
# patch, a check, a refusal: a decision is likely). Pure.
sub coding_thinking_for_turn {
	my ($level, $last_action, $read_streak, $soft, $state) = @_;
	$level = &coding_thinking_level($level);
	# A new pass continues the provider cache slot the previous pass ended in.
	# The caller puts that call's level in `first`; the first request then
	# extends the predecessor in both bytes and options instead of flipping
	# slots, which would pay the whole carried window at full price once (run
	# 235: 106k prompt, 1% cached, then 96% on the next call). The value is
	# consumed, so the second turn adapts as usual. An empty `first` is a call
	# that ran without thinking (a retry); it is ignored rather than muting the
	# new pass, and an unknown value falls back to the configured level.
	my $first;
	if (ref $state eq 'HASH' && exists $state->{'first'}) {
		$first = $state->{'first'};
		delete $state->{'first'};
	}
	return '' unless length $level;
	if (defined $first && !ref $first && length $first && &coding_thinking_level($first) eq $first) {
		return $first;
	}
	$soft = (defined $soft && !ref $soft && "$soft" =~ /^\d+$/) ? $soft + 0 : 6;
	$read_streak = (defined $read_streak && !ref $read_streak && "$read_streak" =~ /^\d+$/)
		? $read_streak + 0 : 0;
	# Once a decision turn escalates the level it sticks for the rest of
	# the run (when the caller passes a $state hashref to hold it in):
	# flipping low/high on alternate turns puts each call in a different
	# provider cache slot, and Ollama Cloud measured 0% cached on every
	# flip against ~45% when alternating slots (2026-12-14 probe). One
	# escalation busts the cache once; flipping back and forth busts it
	# every other call. The first turn keeps the full level without
	# latching, so a survey that follows still drops to low.
	if (ref $state eq 'HASH' && length($state->{'latched'} // '')) {
		return $state->{'latched'};
	}
	my $turn;
	if (ref $last_action ne 'HASH') {
		$turn = $level;
	}
	elsif ($read_streak >= $soft) {
		$turn = $level;
	}
	elsif (&coding_action_read_only($last_action)) {
		$turn = 'low';
	}
	else {
		$turn = $level;
	}
	if (ref $state eq 'HASH' && ref $last_action eq 'HASH' && $turn eq $level) {
		$state->{'latched'} = $level;
	}
	return $turn;
}

# Remember the choices a conversation made. Only the keys the caller names are
# touched, so the model picker cannot reset the thinking switch and vice versa.
# `model` '' deliberately means the house role again, and host goes through the
# host module so a remote choice is read by every route that resolves a host.
sub coding_conversation_config_set {
	my ($conversation, $opt) = @_;
	my $name = &coding_conversation_key($conversation);
	$opt = {} unless ref $opt eq 'HASH';
	if (exists $opt->{'model'}) {
		my $model = defined $opt->{'model'} ? "$opt->{'model'}" : '';
		$model =~ s/[\x00-\x1f\x7f]//g;
		$model =~ s/^\s+|\s+$//g;
		&subs::setting_setter({ app => '__president', setting => 'coding_model_' . $name, value => $model, device => 'all' });
	}
	if (exists $opt->{'thinking'}) {
		my $on = (defined $opt->{'thinking'} && lc("$opt->{'thinking'}") eq 'on') ? 'on' : 'off';
		&subs::setting_setter({ app => '__president', setting => 'coding_thinking_' . $name, value => $on, device => 'all' });
	}
	if (exists $opt->{'thinking_level'}) {
		my $level = &coding_thinking_level($opt->{'thinking_level'});
		&subs::setting_setter({ app => '__president', setting => 'coding_thinking_level_' . $name, value => $level, device => 'all' });
	}
	if (exists $opt->{'folder'}) {
		# An unusable path leaves the stored choice as it was; the config the route
		# answers with still reports the folder the next run will really use.
		&coding_conversation_folder_set($name, $opt->{'folder'});
	}
	if (exists $opt->{'access'}) {
		# Only the deliberate words `off` and `guard` widen the mode; every
		# other value is the sandbox, so a stale or garbled save cannot quietly
		# open a shell.
		my $mode = defined $opt->{'access'} ? lc("$opt->{'access'}") : '';
		$mode =~ s/^\s+|\s+$//g;
		$mode = ($mode eq 'off' || $mode eq 'guard') ? $mode : 'sandbox';
		&subs::setting_setter({ app => '__president', setting => 'coding_access_v2_' . $name, value => $mode, device => 'all' });
	}
	if (exists $opt->{'auto_approve'}) {
		my $on = (defined $opt->{'auto_approve'} && lc("$opt->{'auto_approve'}") eq 'on') ? 'on' : 'off';
		&subs::setting_setter({ app => '__president', setting => 'coding_auto_approve_' . $name, value => $on, device => 'all' });
	}
	if (exists $opt->{'host'}) {
		my $host = defined $opt->{'host'} ? "$opt->{'host'}" : '';
		$host =~ s/^\s+|\s+$//g;
		$host =~ s/[^A-Za-z0-9_-]//g;
		# "This machine" is stored as this machine's signatorial, not the word
		# `local`. On this machine the signatorial still resolves as local, while
		# another device (the phone after the laptop closes) can dial it as a peer
		# and read the same thread. Storing `local` made a conversation started on
		# the laptop invisible to every other device.
		if (!length $host || lc($host) eq 'local') {
			my $mine = &subs::agent_host_sig();
			$host = length $mine ? $mine : 'local';
		}
		&subs::agent_host_set($name, $host);
	}
	return &coding_conversation_config($name);
}

# The archive flag. Unlike the model/host choices this is one value for the
# house, not one per device: an archived thread is archived on the phone that
# pressed Archive and on the laptop that opens the rail next.
# Compact a conversation into a handoff note plus its last two turns. A long
# coding thread re-sends every earlier turn on each run; a compacted thread keeps
# the meaning and drops the transcript. The summary is the thread's own model, so
# it reads the same words the next run will. A person's press is refused while a
# run is live; the worker itself may compact its own queued thread before the
# first call, with { force => 1 }.
sub coding_conversation_compact {
	my ($conversation, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	$conversation = &coding_conversation_key($conversation);
	my $turns = &Manager::coding_conversation_load($conversation);
	return { ok => 0, error => 'this conversation is empty' }
		unless ref $turns eq 'ARRAY' && @{$turns};
	return { ok => 0, error => 'this conversation is already short' }
		if @{$turns} < 6;
	my $current = &coding_run_current($conversation);
	my $state = $current->{'state'} // '';
	# The worker compacts its own thread before the run starts, when the queued
	# state is live but nobody else is writing; a person's press still waits for
	# a stopped run.
	return { ok => 0, error => 'stop the run before compacting this conversation' }
		if !$opt->{'force'} && $state =~ /^(?:queued|active|thinking|subagents|awaiting_approval)$/;
	my $config = &coding_conversation_config($conversation);
	my $model = $config->{'model'} // '';
	my $fallback = $config->{'fallback'} // '';
	return { ok => 0, error => 'no Coding model is set (Configure -> Platform)' }
		unless length $model;
	# The tail of the thread, bounded: the summary is about the work in hand,
	# not a transcript of everything ever said.
	my @recent = @{$turns};
	splice(@recent, 0, @recent - 40) if @recent > 40;
	my $transcript = '';
	foreach my $m (@recent) {
		next unless ref $m eq 'HASH';
		my $role = ($m->{'role'} // '') eq 'assistant' ? 'AGENT' : 'USER';
		my $text = $m->{'content'} // '';
		$text = substr($text, 0, 4000);
		$transcript .= $role . ': ' . $text . "\n\n";
	}
	$transcript = substr($transcript, 0, 60000);
	my $system = "You are compacting a coding conversation for a fresh agent that will not see the transcript. "
		. "Write a handoff note it can act on, under 500 words, with these short headings on their own lines: "
		. "Objective; Requirements; Decisions; Work state; Next move; Files; Context. "
		. "Work state gives Completed, Active and Blocked in one line each. "
		. "Keep every file path, symbol, route, command, setting and version exact; say what was tried and failed; "
		. "do not greet, do not invent, and do not restate the request in general terms.";
	my ($parts, $err) = &subs::ai_chat_parts_with_fallback(
		$model, $fallback,
		[ { role => 'system', content => $system },
		  { role => 'user', content => $transcript } ],
		0, 'coding_assistant', { app => 'coding' },
	);
	return { ok => 0, error => ($err || 'the model returned nothing') } if $err;
	my $summary = &subs::ai_parts_text($parts, 'text');
	$summary = '' unless defined $summary;
	$summary =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'the model returned an empty summary' } unless length $summary;
	my @keep = @{$turns};
	splice(@keep, 0, @keep - 2) if @keep > 2;
	my @next = (
		{ role => 'assistant', content => "Compacted earlier context:\n" . $summary },
		@keep,
	);
	&Manager::coding_conversation_save($conversation, \@next);
	# The compacted thread replaces the history the carried window was taken
	# from, so that window must not be replayed into the next run.
	eval { &subs::agent_store_window_forget($conversation) };
	return {
		ok        => 1,
		compacted => 1,
		before    => scalar @{$turns},
		after     => scalar @next,
		summary_chars => length $summary,
	};
}

sub coding_conversation_archived {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	my $v = &subs::setting_grabber({ app => '__president', setting => 'coding_archived_' . $name, device => 'all' });
	return (defined $v && $v =~ /^(?:1|on|yes|true)$/i) ? 1 : 0;
}

sub coding_conversation_archived_set {
	my ($conversation, $on) = @_;
	my $name = &coding_conversation_key($conversation);
	&subs::setting_setter({ app => '__president', setting => 'coding_archived_' . $name, value => ($on ? 1 : 0), device => 'all' });
	return ($on ? 1 : 0);
}

# The moment a conversation was last emptied. The thread keeps one name, so a
# Forget or a Delete starts a new thread under it; spend banked before that
# moment belongs to the old thread and must not appear in the new one's cost.
# One value for the house, like the archive flag.
sub coding_conversation_epoch {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	my $v = &subs::setting_grabber({ app => '__president', setting => 'coding_conversation_epoch_' . $name, device => 'all' });
	return (defined $v && $v =~ /^[0-9]+$/) ? $v + 0 : 0;
}

sub coding_conversation_epoch_bump {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	my $now = &subs::rightNow();
	&subs::setting_setter({ app => '__president', setting => 'coding_conversation_epoch_' . $name, value => $now, device => 'all' });
	return $now + 0;
}

# Snapshot a run for the panel. The settings row is only the slim live flags:
# the durable copy minus `steps`, plus `steps_len`. `steps` itself lives in
# the JSONL transcript (agent_store_transcript_*) and the agent_step index,
# so a save no longer rewrites the whole ~1MB step list into the settings
# row on every tick; a load re-attaches the steps from the transcript (then
# the durable store). The settings snapshot is deleted once the run reaches
# a terminal state (finished/failed): after that the durable agent_run row
# plus the transcript/agent_step are the history a re-opened panel loads.
sub coding_run_state_save {
	my ($id, $state) = @_;
	return 0 unless defined $id && $id =~ /^[0-9]+$/ && ref $state eq 'HASH';
	# A monotonic version for the panel. The poll and the live WebSocket push both
	# carry it, so a frame that arrives late (or a poll that started before a
	# push) can be dropped instead of drawing the log backwards.
	$state->{'seq'} = (defined $state->{'seq'} ? $state->{'seq'} : 0) + 1;
	# The slim copy both rows carry: no step list (the transcript and
	# agent_step hold it), but the step count a load uses to know what to
	# rebuild. Writing the same list into state_json on each save doubled a
	# long run's database work for a copy nothing reads.
	my $durable = { %{$state} };
	my $steps = delete $durable->{'steps'};
	# The read-only marker is local knowledge about where this list came from,
	# not part of the run; a future load must not inherit it.
	delete $durable->{'steps_loaded'};
	$durable->{'steps_len'} = ref $steps eq 'ARRAY' ? scalar @{$steps} : 0;
	# Dual-write, durable first. A missing or malformed table must never fail
	# the live run, so the durable copy is best-effort and its own module
	# swallows the reason. Doing it before the settings row means a crash
	# between the two leaves the durable copy the newest one a load sees.
	eval { &subs::agent_store_run_save($id, $state, encode_json($durable)) };
	# A terminal run needs no live snapshot: delete its settings row instead
	# of writing it, so finished runs do not strand a ~1MB row forever. The
	# durable row above (with the transcript/agent_step) is its history.
	# db_delete on settings is the house delete (cf. Part30/Misc settings
	# deletes); it also clears the settings memo. Best-effort like the store.
	my $terminal = ($state->{'state'} // '') eq 'finished' || ($state->{'state'} // '') eq 'failed';
	if ($terminal) {
		eval { &subs::db_delete('settings', { app => '__president', setting => 'coding_run_' . $id }) };
	}
	else {
		&subs::setting_setter({
			app     => '__president',
			setting => 'coding_run_' . $id,
			value   => encode_json($durable),
		});
	}
	return 1;
}

sub coding_run_state_load {
	my ($id) = @_;
	return {} unless defined $id && $id =~ /^[0-9]+$/;
	my $raw = &subs::setting_grabber({ app => '__president', setting => 'coding_run_' . $id });
	my $state = eval { decode_json $raw } if defined $raw && length $raw;
	# The setting is the slim live snapshot (live flags win, e.g. cancel/
	# steer); when it is gone (a finished run's row was deleted, or an older
	# run) the durable table is the history a re-opened panel can still show.
	my $from_settings = ref $state eq 'HASH' ? 1 : 0;
	unless ($from_settings) {
		my $stored = eval { &subs::agent_store_run_load($id) };
		$state = ref $stored eq 'HASH' ? $stored : {};
	}
	# The slim snapshot carries no steps. Re-attach them: the JSONL transcript
	# first (eval-guarded: it may not exist yet for an older run/process, and
	# returns undef when there is no file), then, when the state came from
	# the settings and no transcript gave steps, the durable store's copy.
	# Only a copy that actually has steps is attached, so a state with no
	# steps anywhere comes back exactly as it was read.
	my $has_steps = ref $state->{'steps'} eq 'ARRAY' && scalar @{$state->{'steps'}};
	if (!$has_steps && scalar keys %{$state}) {
		my $steps = eval { &subs::agent_store_transcript_steps($id) };
		if (ref $steps ne 'ARRAY' || !scalar @{$steps}) {
			$steps = undef;
			if ($from_settings) {
				my $stored = eval { &subs::agent_store_run_load($id) };
				if (ref $stored eq 'HASH' && ref $stored->{'steps'} eq 'ARRAY'
					&& scalar @{$stored->{'steps'}}) {
					$steps = $stored->{'steps'};
				}
			}
		}
		if (ref $steps eq 'ARRAY') {
			$state->{'steps'} = $steps;
			$state->{'steps_len'} = scalar @{$steps};
		}
	}
	# These steps are the run's history read back, not this process's appends.
	# A caller that saves this state (the manager answering a stop or a steer,
	# the worker's own steer boundary) must update the run row without writing
	# the list again: agent_store_run_save appends only steps a process made, and
	# re-appending a loaded list doubled a live run's transcript and step rows
	# (run 226, 2026-12-14: 17 steps became 34).
	$state->{'steps_loaded'} = 1
		if ref $state eq 'HASH' && ref $state->{'steps'} eq 'ARRAY' && scalar @{$state->{'steps'}};
	return $state;
}

# Queue a run and remember it against the conversation, so a panel that opens
# later finds the newest run without knowing its id.
sub coding_run_enqueue {
	my ($task, $conversation, $note_uuid, $pen_uuid) = @_;
	$task = '' unless defined $task;
	$conversation = 'coding' unless defined $conversation && length $conversation;
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	$note_uuid = '' unless defined $note_uuid;
	$note_uuid =~ s/[^A-Za-z0-9_-]//g;
	# A Pen handoff names the room its answer belongs back in; the worker
	# carries the id (it is not derivable once the conversation is named
	# something else) and files the finished run there.
	$pen_uuid = '' unless defined $pen_uuid;
	$pen_uuid =~ s/[^A-Za-z0-9_-]//g;
	# One writer per conversation: a second ask while a run is in flight would
	# race the first for the worktree, so it is refused before it is queued. A
	# finished, failed or stale run does not block a new one.
	my $current = &coding_run_current($conversation);
	my $in_flight = $current->{'state'} // '';
	die "a run is already going in this conversation\n"
		if $in_flight eq 'queued' || $in_flight eq 'active' || $in_flight eq 'thinking'
			|| $in_flight eq 'subagents' || $in_flight eq 'awaiting_approval';
	my $minion = &coding_minion();
	my %job_data = ( task => $task, conversation => $conversation );
	$job_data{'note_uuid'} = $note_uuid if length $note_uuid;
	$job_data{'pen_uuid'} = $pen_uuid if length $pen_uuid;
	my $id = $minion->enqueue(
		coding_run => [ \%job_data ],
		{ queue => 'coding', attempts => 1 }
	);
	&coding_run_state_save($id, {
		run          => $id + 0,
		conversation => $conversation,
		task         => $task,
		state        => 'queued',
		steps        => [],
		( length $note_uuid ? ( note_uuid => $note_uuid ) : () ),
		( length $pen_uuid ? ( pen_uuid => $pen_uuid ) : () ),
		queued       => &subs::rightNow(),
		updated      => &subs::rightNow(),
	});
	&subs::setting_setter({
		app     => '__president',
		setting => 'coding_run_for_' . $conversation,
		value   => $id,
	});
	return $id;
}

# Turn one open JawnOS note into a coding thread. The conversation name is the
# note's stable identity, so a second night finds the same rail row instead of a
# new one. A run still in flight is left alone; a finished or failed run may be
# asked again, which is what reopening a note is for.
sub coding_note_thread {
	my ($uuid, $text) = @_;
	$uuid = '' unless defined $uuid;
	$uuid =~ s/[^A-Za-z0-9_-]//g;
	$text = '' unless defined $text;
	$text =~ s/^\s+|\s+$//g;
	return { ok => 0, error => 'a note uuid and its words are required' }
		unless length $uuid && length $text;
	my $conversation = 'note-' . $uuid;
	my $current = &coding_run_current($conversation);
	my $state = ($current->{'state'} // '');
	if ($state eq 'queued' || $state eq 'active' || $state eq 'thinking'
		|| $state eq 'subagents' || $state eq 'awaiting_approval') {
		return {
			ok => 1, skipped => 'running',
			run => ($current->{'run'} // 0), conversation => $conversation,
		};
	}
	my $run = eval { &coding_run_enqueue($text, $conversation, $uuid) };
	if ($@) {
		my $why = $@;
		$why =~ s/\s+/ /g;
		return { ok => 0, error => $why || 'the coding queue could not be written' };
	}
	# The run's own end titles the thread; this makes the rail row visible while
	# it is still queued. A title failure must not lose the run.
	eval { &Manager::agent_registry_note('coding', $conversation, [ { role => 'user', content => $text } ]) };
	return { ok => 1, run => $run, conversation => $conversation };
}

# The run the panel for `$conversation` should show: the newest one asked for,
# whether it is queued, active or done. A conversation that never ran anything
# answers `none` rather than an error.
sub coding_run_current {
	my ($conversation) = @_;
	$conversation = 'coding' unless defined $conversation && length $conversation;
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	my $id = &subs::setting_grabber({ app => '__president', setting => 'coding_run_for_' . $conversation });
	return {
		run => 0, conversation => $conversation, state => 'none', steps => [], current => {},
		calls => 0, tokens_in => 0, tokens_out => 0, started => 0, model_ms => 0,
		conversation_calls => 0, conversation_tokens_in => 0, conversation_tokens_out => 0,
		cost => 0, cost_currency => '', cost_text => '',
		run_cost => 0, run_cost_currency => '', run_cost_text => '',
		worker => &coding_worker_alive(),
	} unless defined $id && $id =~ /^[0-9]+$/;
	return &coding_run_view($id);
}

sub coding_worker_alive {
	my $path = &subs::home('~/.president/coding.pid');
	return 0 unless -f $path;
	open(my $fh, '<', $path) or return 0;
	my $pid = <$fh>;
	close $fh;
	$pid = '' unless defined $pid;
	$pid =~ s/\s+//g;
	return 0 unless $pid =~ /^[0-9]+$/ && kill(0, $pid);
	# a recycled pid is not a worker; the command line says which it is. An
	# unreadable command line (no process table, another user) is not evidence
	# against it, so the name test is skipped rather than failed.
	my $cmd = JawnOS::Platform::Process::command_line($pid);
	return 0 if length $cmd && $cmd !~ /Coding\.pl/;
	return 1;
}

# Metered model calls banked for a run, with the tokens they spent: ai_spend
# holds one row per call, so against the step count this is the batching ratio -
# steps per call above 1 rode in actions-batches - and tokens_in/out are the
# run's own token up and down. Every row the run's calls wrote (the parent's and
# a forked subagent's alike) names the run, so the sum is the whole run. 0 when
# the ledger has no rows for it (older runs, unmetered calls).
#
# A live run is read from this in the poll and in every push, so a short cache
# keeps a chatty worker (a snapshot every 700 ms while the model streams) from
# scanning the ledger that often; the poll asks for a fresher answer than the
# push. The cache is per process and only ever grows per run id in flight.
our %coding_run_spend_cache;
sub coding_run_spend {
	my ($id, $ttl) = @_;
	my $empty = { calls => 0, tokens_in => 0, tokens_out => 0, tokens_cached => 0 };
	return $empty unless defined $id && $id =~ /^[0-9]+$/;
	my $now = Time::HiRes::time() * 1000;
	my $cached = $coding_run_spend_cache{$id};
	if ($cached && (!defined $ttl || $now - $cached->{'at'} < $ttl)) {
		return $cached;
	}
	my $row = eval {
		&subs::db_query(
			'select count(*) as n,'
			. ' coalesce(sum(tokens_in), 0) as tokens_in,'
			. ' coalesce(sum(tokens_out), 0) as tokens_out,'
			. ' coalesce(sum(tokens_cached), 0) as tokens_cached'
			. ' from ai_spend where run = ?', "$id")->hashes->[0];
	};
	my $spend = { at => $now, %{$empty} };
	if (ref $row eq 'HASH') {
		$spend->{'calls'}         = ($row->{'n'} // 0) + 0;
		$spend->{'tokens_in'}     = ($row->{'tokens_in'} // 0) + 0;
		$spend->{'tokens_out'}    = ($row->{'tokens_out'} // 0) + 0;
		$spend->{'tokens_cached'} = ($row->{'tokens_cached'} // 0) + 0;
	}
	$coding_run_spend_cache{$id} = $spend;
	if (keys %coding_run_spend_cache > 200) {
		delete @coding_run_spend_cache{ grep { $now - ($coding_run_spend_cache{$_}{'at'} // 0) > 60_000 } keys %coding_run_spend_cache };
	}
	return $spend;
}

# Spend banked for a whole conversation, across every run it has had. The live
# run's own count is in coding_run_spend; this is the thread's lifetime, the
# number the stats line shows as the conversation's cost. Runs are joined by the
# durable agent_run name, and nothing started before the conversation's epoch
# counts: a Forget or a Delete begins a fresh thread under the same name, and the
# money the old one spent must not follow it. A short cache keeps the poll and the
# streaming push from scanning the ledger several times a second.
our %coding_conversation_spend_cache;
sub coding_conversation_spend {
	my ($conversation) = @_;
	my $name = &coding_conversation_key($conversation);
	my $now = Time::HiRes::time() * 1000;
	my $cached = $coding_conversation_spend_cache{$name};
	if ($cached && $now - $cached->{'at'} < 2000) {
		return $cached;
	}
	my $epoch = eval { &coding_conversation_epoch($name) } || 0;
	my $row = eval {
		&subs::db_query(
			'select count(*) as calls,'
			. ' coalesce(sum(s.tokens_in), 0) as tokens_in,'
			. ' coalesce(sum(s.tokens_out), 0) as tokens_out'
			. ' from ai_spend s join agent_run r on r.id = s.run'
			. ' where r.kind = ? and r.name = ?'
			. ' and (? = 0 or cast(coalesce(nullif(r.started, \'\'), 0) as integer) >= ?)',
			'coding', $name, $epoch, $epoch
		)->hashes->[0];
	};
	my $spend = { at => $now, calls => 0, tokens_in => 0, tokens_out => 0 };
	if (ref $row eq 'HASH') {
		$spend->{'calls'}      = ($row->{'calls'} // 0) + 0;
		$spend->{'tokens_in'}  = ($row->{'tokens_in'} // 0) + 0;
		$spend->{'tokens_out'} = ($row->{'tokens_out'} // 0) + 0;
	}
	$coding_conversation_spend_cache{$name} = $spend;
	if (keys %coding_conversation_spend_cache > 100) {
		delete @coding_conversation_spend_cache{ grep { $now - ($coding_conversation_spend_cache{$_}{'at'} // 0) > 60_000 } keys %coding_conversation_spend_cache };
	}
	return $spend;
}

# Turn a token count into the house's money estimate. Both the live run and the
# whole thread are priced through this, so the two figures read at the same rate.
# An unpriced ledger keeps an empty text and the display says it does not know.
sub coding_tokens_cost {
	my ($tokens) = @_;
	$tokens = (defined $tokens && $tokens =~ /^[0-9]+$/) ? $tokens + 0 : 0;
	my $cost = { cost => 0, cost_currency => '', cost_text => '' };
	return $cost unless $tokens > 0;
	my $per_k = eval { &subs::ai_token_price('1w') };
	return $cost unless defined $per_k && $per_k > 0;
	my $money = $per_k * $tokens / 1000;
	my $currency = eval { &subs::crypto_report_currency() } || 'USD';
	$cost->{'cost'} = $money;
	$cost->{'cost_currency'} = $currency;
	$cost->{'cost_text'} = &subs::currency_money($money) . ' ' . $currency;
	$cost->{'price_per_k'} = $per_k;
	return $cost;
}

# The thread's spend priced at the house's inferred rate. `per_k` is what the
# balance readings say a thousand tokens cost (ai_token_price); the text is
# ready for the stats line, so the browser does not need the currency picker or
# a second money format.
sub coding_conversation_cost {
	my ($conversation) = @_;
	my $spend = &coding_conversation_spend($conversation);
	my $tokens = ($spend->{'tokens_in'} || 0) + ($spend->{'tokens_out'} || 0);
	return {
		conversation_calls      => $spend->{'calls'} || 0,
		conversation_tokens_in  => $spend->{'tokens_in'} || 0,
		conversation_tokens_out => $spend->{'tokens_out'} || 0,
		%{ &coding_tokens_cost($tokens) },
	};
}

sub coding_run_calls {
	my ($id) = @_;
	return (&coding_run_spend($id))->{'calls'};
}

# Is this run still held on an older build? A bump does not move a run in
# flight: the worker keeps the build it started with until the job ends, then
# recycles. The panel says so, instead of leaving a person to wonder why a run
# that began before the newest version is still on the old one. Only a run that
# can still act is held; a finished one has nothing waiting on it, and both
# versions must be known, so an older snapshot (or a run recorded before this
# field existed) never claims a difference it cannot prove.
sub coding_run_restart_waiting {
	my ($state, $tree_version) = @_;
	$state = {} unless ref $state eq 'HASH';
	return 0 unless ($state->{'state'} // '') =~ /^(?:active|awaiting_approval)$/;
	my $run_version = $state->{'version'} // '';
	return 0 unless length $run_version && defined $tree_version && length $tree_version;
	return $run_version eq $tree_version ? 0 : 1;
}

sub coding_run_view {
	my ($id, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $state = &coding_run_state_load($id);
	my $spend = &coding_run_spend($id, 500);
	my $tree_version = &subs::jawn_version();
	my $all_steps = ref $state->{'steps'} eq 'ARRAY' ? $state->{'steps'} : [];
	# A poller already holds the steps it has drawn; `from` sends only the new
	# tail. A long run's whole step list (a write's full content included) was
	# re-sent every second, which cost more on the wire and in the decode than
	# drawing the one or two new steps did. A missing or out-of-range value
	# sends the whole list, so a first look (and an older caller) still works.
	my $from = (defined $opts->{'from'} && $opts->{'from'} =~ /^\d+$/) ? $opts->{'from'} + 0 : 0;
	$from = 0 if $from > scalar @{$all_steps};
	my @tail = $from < scalar @{$all_steps} ? @{$all_steps}[ $from .. $#{$all_steps} ] : ();
	my $window_trim = ref $state->{'window_trim'} eq 'HASH' ? $state->{'window_trim'} : {};
	my $view = {
		run          => (defined $id && $id =~ /^[0-9]+$/) ? $id + 0 : 0,
		conversation => ($state->{'conversation'} // ''),
		task         => ($state->{'task'} // ''),
		state        => ($state->{'state'} // 'none'),
		seq          => ($state->{'seq'} // 0) + 0,
		calls        => $spend->{'calls'},
		tokens_in    => $spend->{'tokens_in'},
		tokens_out   => $spend->{'tokens_out'},
		tokens_cached => ($spend->{'tokens_cached'} // 0) + 0,
		cache_rate   => (($spend->{'tokens_in'} // 0) > 0
			? int(100 * ($spend->{'tokens_cached'} // 0) / $spend->{'tokens_in'} + 0.5) : 0),
		started      => ($state->{'started'} // 0) + 0,
		model_ms     => ($state->{'model_ms'} // 0) + 0,
		semantic_mode => ($state->{'semantic_mode'} // ''),
		tools        => &coding_tool_counts($all_steps),
		# What the model window cost this run: how many turns sent a shortened
		# history, and what that saved. A run that never trimmed reads zeros, and
		# the panel says nothing. The durable record keeps every step regardless.
		window_trim  => {
			trims        => ($window_trim->{'trims'} // 0) + 0,
			chars_elided => ($window_trim->{'chars_elided'} // 0) + 0,
			tokens_saved => ($window_trim->{'tokens_saved'} // 0) + 0,
		},
		step_start   => $from,
		steps_len    => scalar @{$all_steps},
		steps        => \@tail,
		children     => ($state->{'children'} // 0) + 0,
		current      => (ref $state->{'current'} eq 'HASH' ? $state->{'current'} : {}),
		pending_commit => (ref $state->{'pending_commit'} eq 'HASH' ? $state->{'pending_commit'} : {}),
		pending_terminal => (ref $state->{'pending_terminal'} eq 'HASH' ? $state->{'pending_terminal'} : {}),
		access       => ($state->{'access'} // 'sandbox'),
		phase        => ($state->{'phase'} // 'write'),
		refused_tools => (ref $state->{'refused_tools'} eq 'HASH' ? $state->{'refused_tools'} : {}),
		stop_reason  => ($state->{'stop_reason'} // ''),
		final        => ($state->{'final'} // ''),
		version      => ($state->{'version'} // ''),
		tree_version => $tree_version,
		# True while this run is deliberately finishing on the build it started
		# on because a newer one has landed. The recycle waits for the job to
		# end, so the panel can name the wait instead of leaving it invisible.
		restart_waiting => &coding_run_restart_waiting($state, $tree_version),
		title        => ($state->{'title'} // ''),
		error        => ($state->{'error'} // ''),
		queued       => ($state->{'queued'} // 0) + 0,
		land         => (ref $state->{'land'} eq 'HASH' ? $state->{'land'} : {}),
		land_pending => ($state->{'land_pending'} // 0) + 0,
		worktree     => ($state->{'worktree'} // ''),
		updated      => ($state->{'updated'} // 0) + 0,
		finished     => ($state->{'finished'} // 0) + 0,
		cancel       => ($state->{'cancel'} // 0) ? 1 : 0,
		worker       => &coding_worker_alive(),
	};
	# The run's own spend and the thread's lifetime spend, both priced from the
	# balance readings, sit beside the token counts: the line says what this run
	# has cost so far and what the whole conversation has cost.
	my $run_cost = &coding_tokens_cost(($spend->{'tokens_in'} || 0) + ($spend->{'tokens_out'} || 0));
	$view->{'run_cost'} = $run_cost->{'cost'};
	$view->{'run_cost_currency'} = $run_cost->{'cost_currency'};
	$view->{'run_cost_text'} = $run_cost->{'cost_text'};
	my $cost = &coding_conversation_cost($view->{'conversation'});
	$view->{$_} = $cost->{$_} for keys %{$cost};
	# A run whose job row vanished (the master wipes ~/.president/minion.db on
	# a reload) and whose worker never wrote a finish is stale, not forever
	# queued. Say so instead of leaving the panel polling.
	my $job = eval { &coding_minion()->job($id) };
	if ($job) {
		my $info = eval { $job->info } || {};
		my $minion_state = $info->{'state'} // '';
		if ($minion_state eq 'failed' && ($view->{'state'} eq 'queued' || $view->{'state'} eq 'active')) {
			$view->{'state'} = 'failed';
			$view->{'error'} = $info->{'error'} if defined $info->{'error'} && length $info->{'error'};
		}
	}
	elsif ($view->{'state'} eq 'queued' || $view->{'state'} eq 'active') {
		$view->{'state'} = 'stale';
		$view->{'error'} = 'the background coding process is not running this job';
	}
	# A review only a running worker will ever take. Polling it forever, with
	# buttons that answer into the void, is worse than saying it is over.
	if ($view->{'state'} eq 'awaiting_approval' && !$view->{'worker'}) {
		$view->{'state'} = 'stale';
		$view->{'error'} = 'the background coding process is not running, so nothing would take the answer';
	}
	return $view;
}

# Ask a running job to stop after the step it is on. Minion has no cross-process
# cancel for a job already executing; the loop reads this flag between steps.
sub coding_run_cancel {
	my ($id) = @_;
	return 0 unless defined $id && $id =~ /^[0-9]+$/;
	my $state = &coding_run_state_load($id);
	return 0 unless ref $state eq 'HASH' && scalar keys %{$state};
	# The request gets its own setting, not just the state blob: the worker
	# saves the whole state after every step and every live delta, and a save
	# prepared before this one would write the flag back to 0. The setting is a
	# single row nothing else rewrites, so a Stop survives.
	&subs::setting_setter({
		app     => '__president',
		setting => 'coding_cancel_' . $id,
		value   => &subs::rightNow(),
	});
	$state->{'cancel'} = 1;
	$state->{'updated'} = &subs::rightNow();
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $state->{'conversation'}, $state);
	return 1;
}

# Whether a Stop has been asked for this run: the durable setting first, then
# the snapshot's own flag (an older run, or a request that only reached the
# state). A worker checks this between steps, so the flag can never be lost to a
# state save racing it.
sub coding_run_cancel_requested {
	my ($id) = @_;
	return 0 unless defined $id && $id =~ /^[0-9]+$/;
	my $v = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_cancel_' . $id }) };
	return 1 if defined $v && $v =~ /^\d+$/ && $v > 0;
	my $state = &coding_run_state_load($id);
	return (ref $state eq 'HASH' && $state->{'cancel'}) ? 1 : 0;
}

# A person's word to a run that is already going. The run finishes the step it
# is on, then the loop reads this between steps and joins it to the conversation
# as a user turn before the next model call - so a steer changes course without
# losing the run's place. Notes are queued, so two in one step both land, in order.
sub coding_run_steer {
	my ($id, $text) = @_;
	return 0 unless defined $id && $id =~ /^[0-9]+$/;
	$text = defined $text ? "$text" : '';
	$text =~ s/^\s+|\s+$//g;
	return 0 unless length $text;
	my $state = &coding_run_state_load($id);
	return 0 unless ref $state eq 'HASH' && scalar keys %{$state};
	# a stopped or settled run has nobody left to read the note
	my $run_state = $state->{'state'} // '';
	return 0 if $state->{'cancel'} || $run_state =~ /^(?:finished|failed|stale|none)$/;
	my $notes = ref $state->{'steer'} eq 'ARRAY' ? $state->{'steer'} : [];
	push @{$notes}, { text => $text, at => &subs::rightNow() };
	$state->{'steer'} = $notes;
	$state->{'updated'} = &subs::rightNow();
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $state->{'conversation'}, $state);
	return 1;
}

# Queue a settled run's branch from the panel. The run already committed; this
# is the step a spent turn budget or a stray done can leave out, and it used to
# leave a branch nobody queued. It enqueues without --wait, so the request
# returns with the ticket and the coordinator lands it in its own time; the
# verdict is `perl scripts/land_status.pl --branch <branch>`.
sub coding_land_run {
	my ($id) = @_;
	return { ok => 0, error => 'no run' } unless defined $id && $id =~ /^[0-9]+$/;
	my $state = &coding_run_state_load($id);
	return { ok => 0, error => 'no run' } unless ref $state eq 'HASH' && scalar keys %{$state};
	my $conversation = $state->{'conversation'} // '';
	my $worktree = $state->{'worktree'} // '';
	if (!length $worktree) {
		$worktree = eval { $subs::coding_conversation_repo->($conversation) } // '';
	}
	return { ok => 0, error => 'this run has no worktree to queue' }
		unless length $worktree && -d $worktree;
	my ($ahead) = $subs::coding_git_run->('git', '-C', $worktree, 'rev-list', '--count', 'origin/working..HEAD');
	$ahead = '' unless defined $ahead;
	$ahead =~ s/\s+//g;
	$ahead = 0 unless $ahead =~ /^\d+$/;
	return { ok => 0, error => 'the branch has no commits to queue' } unless $ahead > 0;
	my $cmd = 'cd ' . &subs::coding_shell_quote($worktree)
		. ' && perl scripts/land_enqueue.pl --trunk working --json'
		. (&coding_conversation_auto_approve($conversation) ? ' --allow-dirty' : '') . ' 2>&1';
	my $out = `$cmd`;
	$out = '' unless defined $out;
	my $row;
	foreach my $line ( split /\n/, $out ) {
		next unless $line =~ /^\s*\{/;
		$row = eval { decode_json($line) };
		last if ref $row eq 'HASH' && scalar keys %{$row};
	}
	return { ok => 0, error => 'the queue did not answer', said => substr($out, 0, 400) }
		unless ref $row eq 'HASH' && scalar keys %{$row};
	if (!$row->{'ok'}) {
		return { ok => 0, error => ($row->{'message'} // 'the queue refused it'), said => substr($out, 0, 400) };
	}
	$state->{'land'} = {
		at     => &subs::rightNow(),
		ok     => 1,
		queued => 1,
		ticket => $row->{'id'} // '',
		branch => $row->{'branch'} // '',
		said   => 'queued as ticket ' . ($row->{'id'} // '?'),
	};
	$state->{'updated'} = &subs::rightNow();
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $conversation, $state);
	return {
		ok       => 1,
		ticket   => ($row->{'id'} // ''),
		branch   => ($row->{'branch'} // ''),
		position => $row->{'position'},
	};
}

# The model's reply as one action, or undef when the turn was prose. Kept pure
# so the fallback parsing is testable without a model.
sub coding_parse_action {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	my $action = eval { decode_json $text };
	return $action if ref $action eq 'HASH'
		&& (($action->{'action'} // '') ne ''
			|| (ref $action->{'actions'} eq 'ARRAY' && @{ $action->{'actions'} }));
	# A model sometimes emits several JSON actions in one reply, or prose around
	# them. Collect every complete object: one returns itself (the old
	# behaviour), several return as one batch when every one of them is a
	# read-only action the batch validator accepts - a model that reaches for
	# parallel calls gets them, in the one turn it already spent. A reply
	# mixing a write verb in falls back to its first object alone, exactly as
	# before, so nothing is ever reordered into an execution it did not ask
	# for in that order.
	my @found;
	my ($depth, $start, $in_string, $escape) = (0, -1, 0, 0);
	for my $i ( 0 .. length($text) - 1 ) {
		my $ch = substr($text, $i, 1);
		if ($in_string) {
			if ($escape) { $escape = 0; next; }
			if ($ch eq '\\') { $escape = 1; next; }
			$in_string = 0 if $ch eq '"';
			next;
		}
		if ($ch eq '"') { $in_string = 1; next; }
		if ($ch eq '{') { $start = $i if $start < 0; $depth++; next; }
		next unless $ch eq '}' && $depth > 0;
		$depth--;
		next unless $depth == 0 && $start >= 0;
		my $candidate = substr($text, $start, $i - $start + 1);
		my $obj = eval { decode_json $candidate };
		if (ref $obj eq 'HASH'
			&& (($obj->{'action'} // '') ne ''
				|| (ref $obj->{'actions'} eq 'ARRAY' && @{ $obj->{'actions'} }))) {
			push @found, $obj;
		}
		$start = -1;
	}
	return undef unless @found;
	return $found[0] if @found == 1;
	my ($list, $err) = &coding_batch_validate({ actions => \@found }, 0);
	return $err ? $found[0] : { actions => $list };
}

# A reply that was an attempted action but did not parse: it opens a JSON
# object (possibly cut off by an output limit) or carries an `"action"` key.
# Prose is not this, and prose is a final answer rather than a broken turn.
sub coding_looks_like_action {
	my ($text) = @_;
	return 0 unless defined $text && length $text;
	return 1 if $text =~ /^\s*[<\[]/;
	return 1 if $text =~ /^\s*\{/;
	return 1 if $text =~ /\{\s*"action"\s*:/;
	# Some models answer in a tool-call block instead of the one JSON object this
	# agent asks for. That is an attempted action, never a final answer, so the
	# loop retries with the JSON instruction and fails loudly if it persists.
	# A final that opens with < or [ is already caught above; these catch a tag
	# anywhere in the reply, including <tool_result>/<tool_use> and the Anthropic
	# <antml:invoke> / </output> shapes.
	return 1 if $text =~ m{</?(?:[A-Za-z_]+[.:])?(?:invoke|result|tool_call|tool_use|tool_result|function_call|arguments|parameter|output|name)\b[^>]*>}i;
	return 0;
}

# The verbs one {"actions":[...]} batch may carry, parent and child. A child
# gets the read-only investigation and check verbs (list, read, grep, git,
# tests_for, test, locate, help, semantic). A parent may also batch the checked commands (run,
# terminal) and the writes (write, patch, test): items run in order through
# the same gates as lone actions, and the batch loop snapshots a write's
# targets first so a refused item rolls the whole batch back. commit, bump,
# learn and the turn-ending verbs stay lone - they are the run's own finish.
sub coding_batch_validate {
	my ($action, $child, $located, $access) = @_;
	return (undef, undef) unless ref $action eq 'HASH' && defined $action->{'actions'};
	my $list = $action->{'actions'};
	return (undef, 'a batch needs an "actions" list of batchable actions')
		unless ref $list eq 'ARRAY' && @{$list};
	return (undef, "a batch carries at most $coding_batch_max actions; split the rest into the next turn")
		if @{$list} > $coding_batch_max;
	# semantic is the answer to the person's words; a grep of those same words
	# in the same reply competes with it, and the model followed the grep in the
	# measured probes. Keep the two in separate turns, and let semantic's best
	# match be read or patched.
	if (!$child && @{$list} >= 2) {
		my @verbs = map { ref $_ eq 'HASH' ? ($_->{'action'} // '') : '' } @{$list};
		if ((grep { $_ eq 'semantic' } @verbs) && (grep { $_ eq 'grep' } @verbs)) {
			return (undef, 'a batch cannot carry semantic and grep together: ask semantic alone, read or patch its best match (it carries the code and the tests), then grep only for a literal you still need. A grep of the same words competes with the answer.');
		}
	}
	my %ok = $child
		? map { $_ => 1 } qw(list read grep git tests_for test locate help semantic)
		: map { $_ => 1 } qw(list read grep git tests_for locate help sql web_search web_fetch semantic run terminal screen webui write patch test);
	# The names this batch has located so far: seeded from the run, then each
	# locate item in order, so [locate X, grep X] is allowed while a bare
	# grep X is not.
	my %located_so_far = ref $located eq 'HASH' ? %{$located} : ();
	foreach my $i (0 .. $#{$list}) {
		my $sub = $list->[$i];
		return (undef, 'batch item ' . ($i + 1) . ' is not an action object')
			unless ref $sub eq 'HASH';
		return (undef, 'batch item ' . ($i + 1) . ' nests another batch; send its actions flat')
			if defined $sub->{'actions'};
		my $verb = $sub->{'action'} // '';
		return (undef, 'batch item ' . ($i + 1) . ' has no "action" verb')
			unless length $verb;
		return (undef, $child
			? "batch item " . ($i + 1) . " ($verb): a subagent batch may carry only list, read, grep, git, tests_for, test, locate, help and semantic; drop $verb or send an allowed verb alone"
			: "batch item " . ($i + 1) . " ($verb) cannot batch; batch only list, read, grep, git, tests_for, locate, help, sql, web_search, web_fetch, semantic, run, terminal, screen, webui, write, patch, test - send $verb alone next turn")
			unless $ok{$verb};
		if (!$child && $verb eq 'locate') {
			my $name = $sub->{'name'} // '';
			$located_so_far{$name} = 1 if length $name;
		}
		# A batch is where most greps ride, so the name rule has to hold here
		# too: grepping a symbol name is the declare-then-use step that locate
		# answers in one line. [locate X, grep X] is the intended batch. The rule
		# is the same in every access mode: a shell does not make a name a literal.
		if (!$child && $verb eq 'grep' && ref $located eq 'HASH') {
			my $name = &coding_name_pattern($sub->{'pattern'});
			if (length $name && !$located_so_far{$name}) {
				return (undef, 'batch item ' . ($i + 1) . ' greps the name ' . $name
					. '; ask locate ' . $name . ' ("body":true) first - it gives the declaration and its body, '
					. 'then batch the grep for its uses. A name is not a literal.');
			}
		}
	}
	return ($list, undef);
}

# Snapshot every file a batch's write/patch items will touch, before item one
# runs: its path, whether it existed, and its text (small files only - a file
# past the cap is recorded as absent-sized and skipped by the rollback, which
# is still better than no batch). coding_batch_rollback puts them all back,
# so a refused item mid-batch leaves nothing from the batch behind.
sub coding_batch_snapshot {
	my ($list) = @_;
	my %backup;
	return \%backup unless ref $list eq 'ARRAY';
	foreach my $sub (@{$list}) {
		next unless ref $sub eq 'HASH';
		my $verb = $sub->{'action'} // '';
		next unless $verb eq 'write' || $verb eq 'patch';
		my @paths;
		if ($verb eq 'patch' && ref $sub->{'patches'} eq 'ARRAY') {
			push @paths, map { (ref $_ eq 'HASH') ? ($_->{'path'} // $sub->{'path'}) : undef } @{ $sub->{'patches'} };
		}
		else {
			push @paths, $sub->{'path'};
		}
		foreach my $p (@paths) {
			next unless defined $p && length $p;
			my $rel = $p;
			$rel =~ s{^\./+}{};
			$rel =~ s{^/+}{};
			next if exists $backup{$rel};
			my $abs = &coding_path($p);
			next unless defined $abs && length $abs;
			if (-f $abs && (-s $abs // 0) < 1_000_000) {
				my $text = eval {
					open my $fh, '<', $abs or die $!;
					local $/;
					my $t = <$fh>;
					close $fh;
					$t // '';
				};
				# An unreadable file is skipped, never recorded as empty:
				# rollback must not truncate what it could not snapshot.
				$backup{$rel} = defined $text
					? { abs => $abs, exists => 1, text => $text }
					: { abs => $abs, skip => 1 };
			}
			elsif (-e $abs) {
				# Too large to snapshot: rollback leaves it alone rather than
				# mistaking it for a file the batch created.
				$backup{$rel} = { abs => $abs, skip => 1 };
			}
			else {
				$backup{$rel} = { abs => $abs, exists => 0, text => '' };
			}
		}
	}
	return \%backup;
}

sub coding_batch_rollback {
	my ($backup) = @_;
	return 0 unless ref $backup eq 'HASH';
	my $n = 0;
	foreach my $rel (keys %{$backup}) {
		my $rec = $backup->{$rel};
		next unless ref $rec eq 'HASH' && defined $rec->{'abs'} && length $rec->{'abs'};
		next if $rec->{'skip'};
		if ($rec->{'exists'}) {
			&coding_write_file($rec->{'abs'}, $rec->{'text'} // '');
			$n++;
		}
		elsif (-e $rec->{'abs'}) {
			unlink $rec->{'abs'};
			$n++;
		}
	}
	return $n;
}

# A grep pattern that is really a code name: one bare identifier carrying an
# uppercase letter or an underscore. It is the shape where.pl answers with the
# declaration (and its body), so a grep for it is a turn spent rediscovering
# the file. Lowercase words, phrases, patterns and paths are not this.
sub coding_name_pattern {
	my ($pattern) = @_;
	$pattern = '' unless defined $pattern;
	$pattern =~ s/^\s+|\s+$//g;
	return '' unless $pattern =~ /^[A-Za-z_][A-Za-z0-9_]*$/;
	return '' unless $pattern =~ /[A-Z_]/;
	return $pattern;
}

# Whether a single batchable read is bounced back once, unexecuted, so the
# model resends it inside an actions-batch. Prompting alone did not take:
# three measured probes after the batch-by-default wording (v0.1.5509,
# v0.1.5511) ran 49 read-only steps and not one batch - the first single
# action sets the precedent the whole history then copies. One bounce per
# run, and none once a real batch (>= 2 items) has run: a genuinely lone
# read resends alone and executes, so dependent reads after the first cost
# nothing extra. $bounced/$batched are the loop's flags; '' means run it.
sub coding_batch_bounce {
	my ($action, $child, $bounced, $batched) = @_;
	return '' if $bounced || $batched;
	return '' unless ref $action eq 'HASH' && !defined $action->{'actions'};
	# locate, semantic and grep stay out of the batch bounce: the first two are
	# first moves whose answer the next read or patch follows, and a grep after
	# one of them is a deliberate literal, not a read to gather.
	my %ok = $child
		? map { $_ => 1 } qw(list read)
		: map { $_ => 1 } qw(list read git tests_for help);
	return '' unless $ok{ $action->{'action'} // '' };
	return $child
		? "refused: that read can batch. Send ONE actions-batch - {\"actions\":[{...},{...}]} with up to $coding_batch_max list/read actions for every independent read you need next, and the answers come back together labelled [1/N]. Do not spend a turn per read. If this turn truly needs only this one read, send it alone again and it will run."
		: "refused: that read can batch. Send ONE actions-batch - {\"actions\":[{...},{...}]} with up to $coding_batch_max read-only actions (list, read, git, tests_for, help, run, terminal, write, patch, test) for every independent read you need next, and the answers come back together labelled [1/N]. Do not spend a turn per read. If this turn truly needs only this one read, send it alone again and it will run.";
}

# Whether a single grep bounces, unexecuted, toward the tool that answers it.
#
# Two rules, both measured: the probes used locate about 0-1 times per run
# while grep ran 22-100, and a quarter to a third of those greps were a bare
# name where.pl declares in one line. So:
#
# - A pattern that is a name (coding_name_pattern) bounces once per name until
#   that name has been through locate in this run; the same name greps freely
#   after that, because "where is it used" is a real grep.
# - Any other first grep still bounces once per run until locate or semantic
#   has run, as before.
#
# Both rules hold in every access mode, Guard and Off included: a shell makes a
# survey cheap, not a name search right. A resend executes, so a literal the
# indexes cannot know is never blocked for long. Parent only: a child may not
# locate or semantic. $state is the loop's hash ({once, "name:X"}), $located
# the run's set of located names; '' means run it. $access is accepted for
# callers but no longer relaxes the rule.
sub coding_locate_bounce {
	my ($action, $state, $located, $access) = @_;
	return '' unless ref $action eq 'HASH' && !defined $action->{'actions'};
	return '' unless ($action->{'action'} // '') eq 'grep';
	$state = {} unless ref $state eq 'HASH';
	$located = {} unless ref $located eq 'HASH';
	my $name = &coding_name_pattern($action->{'pattern'});
	if (length $name) {
		return '' if $located->{$name};
		return '' if $state->{'name:' . $name};
		$state->{'name:' . $name} = 1;
		return 'refused: "' . $name . '" is a name, not a literal. Ask locate first: '
			. '{"action":"locate","name":"' . $name . '","body":true} - it gives the declaration and its body in one step. '
			. 'After that, send this grep again if you need where it is used, and it will run.';
	}
	return '' if $state->{'once'} || $state->{'seen'};
	$state->{'once'} = 1;
	return 'refused: before grepping for where something lives, use locate (scripts/where.pl) for a name, route or file, or semantic for a plain-words description - they answer in one step what grep takes several to find. Grep is for a literal, a string or a comment the indexes do not know. If this grep is for such a literal, send it alone again and it will run.';
}

# One line naming what a batch item asked for, capped, for its [i/n] header.
sub coding_batch_label {
	my ($action) = @_;
	$action = {} unless ref $action eq 'HASH';
	my $verb = $action->{'action'} // '';
	my $detail = $action->{'path'} // $action->{'name'} // $action->{'pattern'}
		// $action->{'app'} // $action->{'query'} // $action->{'paths'} // '';
	$detail = join(', ', @{ $action->{'paths'} }) if ref $detail eq 'ARRAY';
	$detail = "$detail";
	$detail =~ s/\s+/ /g;
	$detail = substr($detail, 0, 120) if length($detail) > 120;
	return length($detail) ? "$verb $detail" : $verb;
}

# The answers of a batch as one observation: a labelled block per item, each
# trimmed, the whole capped. Pure, so the caps are testable without a model.
sub coding_batch_combine {
	my ($items) = @_;
	$items = [] unless ref $items eq 'ARRAY';
	my $n = scalar @{$items};
	my $out = '';
	foreach my $i (0 .. $#{$items}) {
		my $item = $items->[$i] || {};
		my $obs = defined $item->{'obs'} ? "$item->{'obs'}" : '';
		$obs =~ s/\x00//g;
		if (length($obs) > $coding_batch_item_chars) {
			$obs = substr($obs, 0, $coding_batch_item_chars) . "\n... [batch item trimmed]";
		}
		$out .= '[' . ($i + 1) . "/$n] " . &coding_batch_label($item->{'action'}) . "\n$obs\n\n";
	}
	$out =~ s/\n+\z/\n/;
	return $out unless length($out) > $coding_batch_total_chars;
	return substr($out, 0, $coding_batch_total_chars) . "\n... [batch trimmed]";
}

# ---- the model window --------------------------------------------------------
# Every turn rebuilt the model's history from the run's line stream - the
# thread, the task, and one ACTION/OBSERVATION pair per turn - and sent all of
# it, so a run that read a few large files paid for them on every later call
# (one real run reached 108k prompt tokens). The window keeps turns verbatim
# until a character budget and replaces the oldest with one line saying what was
# tried and what came back. The newest observation and the task are never elided,
# and a step that staged something for the person's yes is kept as well.
#
# The elision boundary is sticky, not a sliding `newest six'. A sliding boundary
# rewrites the middle of the prompt every turn: the provider's prefix cache ends
# where the first summarised turn begins, so the whole recent tail was re-read at
# full price on every call (measured 17-54% cache on a run that should have been
# 95%+). The caller carries `keep_from` across the run; turns stay verbatim until
# the budget is exceeded, then a batch of the oldest is compacted at once. Between
# compactions the prompt is append-only, so a provider cache can hold all of it.
#
# Only the prompt shrinks. @lines is still the run's own stream, and the durable
# record (the state's steps, the ledger, the transcript) keeps every byte, so
# the panel and the next thread read the whole run.
our $coding_window_cap = 60000;     # characters (~15k tokens): when no context is known
# After a compaction, leave this share of the budget free. Filling to the brim
# would force another one-turn compaction on the next call; the low-water mark
# buys a run of append-only turns between batches.
our $coding_window_compact_ratio = 0.7;
our $coding_window_observation = 12000; # one turn's observation ceiling (~3k tokens)
our $coding_window_summary_bytes = 220;
# The budget's conservative ratio. English and source code run about four
# characters to a token, so a window planned at three leaves a quarter of its
# room in hand for the tokenizer to disagree with us.
our $coding_window_token_chars = 3;
# The smallest window worth sending: a task line and the newest tail. A role
# context too small for anything more still gets this, and the staged
# degradation above it still applies.
our $coding_window_floor = 4000;
# What a count of characters is worth in tokens, for the counter a person
# reads. Four characters to a token is the house's prompt estimator's ratio
# (ai_ollama_prompt_tokens); the budget above plans at three, so it
# under-fills rather than overruns.
our $coding_window_estimate_chars = 4;

# The window's character cap for a model's context. num_ctx is the model's whole
# window, and the system prompt and the output budget are spent from it too, so
# only what is left may carry the run's history. `undef` (a provider that does
# not report a window) keeps the fixed fallback. Pure: nothing is read here, so
# the arithmetic is testable without a model or a machine.
sub coding_window_budget {
	my ($num_ctx, $system_chars, $output_tokens) = @_;
	return $coding_window_cap
		unless defined $num_ctx && !ref $num_ctx && $num_ctx =~ /^\d+$/ && $num_ctx > 0;
	$system_chars = 0 unless defined $system_chars && !ref $system_chars && $system_chars =~ /^\d+$/;
	$output_tokens = 0 unless defined $output_tokens && !ref $output_tokens && $output_tokens =~ /^\d+$/;
	# One system message costs a few tokens of framing on top of its text.
	my $system_tokens = int(($system_chars + $coding_window_token_chars - 1) / $coding_window_token_chars) + 4;
	my $cap = int(($num_ctx - $system_tokens - $output_tokens) * $coding_window_token_chars);
	return $cap < $coding_window_floor ? $coding_window_floor : $cap;
}

# The window's cap for a model, resolved from the model's own context on the
# machine making the call. The window is a fact about the selected model, so it
# is known for every provider: a local daemon states it (ai_model_context_window
# reads `/api/show` once per model), a hosted family publishes it, and a peer's
# model is resolved here rather than asked of the peer. A local daemon's role
# setting still applies, because that is the num_ctx the call actually sends. A
# model whose window this house cannot know keeps the fixed fallback.
sub coding_window_cap_for {
	my ($model, $system_chars, $thinking) = @_;
	$model = '' unless defined $model && !ref $model;
	return $coding_window_cap unless length $model;
	my $window = eval { &subs::ai_model_context_window($model) };
	return $coding_window_cap unless defined $window && $window =~ /^\d+$/ && $window > 0;
	my $provider = eval { &subs::ai_model_provider($model) } // '';
	my $opt = {};
	my $num_ctx;
	if ($provider eq 'ollama' && $model !~ /:[\w.-]*cloud\b/i) {
		$opt = eval { &subs::ai_ollama_role_override('coding_assistant') };
		$opt = {} unless ref $opt eq 'HASH';
		$num_ctx = eval { &subs::ai_ollama_num_ctx($model, &subs::ai_mem_available(), 'coding_assistant', $opt) };
	}
	else {
		$num_ctx = eval { &subs::ai_model_context_budget($model, &subs::ai_mem_available()) };
	}
	return $coding_window_cap unless defined $num_ctx && $num_ctx =~ /^\d+$/;
	my $output = eval { &subs::ai_ollama_predict_budget($model, 'coding_assistant', $opt, $thinking) };
	$output = 0 unless defined $output && $output =~ /^\d+$/;
	return &coding_window_budget($num_ctx, $system_chars, $output);
}

# ---- keeping the model context warm -----------------------------------------
# A local Ollama daemon unloads a model (and its KV cache) when keep_alive runs
# out, a hosted provider expires its prefix cache after a quiet stretch, and a
# different model call can evict the cached prefix altogether. A coding run is
# quiet for minutes while a terminal command, a test or a review wait runs, and
# the next turn then re-reads the whole conversation at full price. While the
# worker waits, the run pings its own model with the stable prefix it last sent
# (system + history) plus a tiny trailing user message and a one-token output
# cap: the cache stays warm and the next turn extends that same prefix.
#
# How long a quiet stretch may last before a ping. This is the fallback default;
# Configure -> Plat carries a per-provider Ping interval setting (0 turns pings
# off for that provider), read through ai_model_ping_seconds. Two minutes leaves
# margin under a typical five-minute prefix-cache TTL and a local daemon's
# 15-minute keep_alive, and a five-minute terminal command pays at most two
# pings.
our $coding_ping_seconds = 120;

# Whether a quiet stretch is long enough to ping. Pure, so the gate is tested
# without waiting or a model.
sub coding_ping_due {
	my ($last, $now, $interval) = @_;
	$last = (defined $last && !ref $last && $last =~ /^\d+(?:\.\d+)?$/) ? $last + 0 : 0;
	$now = (defined $now && !ref $now && $now =~ /^\d+(?:\.\d+)?$/) ? $now + 0 : 0;
	$interval = $coding_ping_seconds
		unless defined $interval && !ref $interval && $interval =~ /^\d+(?:\.\d+)?$/;
	return 0 if $interval <= 0;
	return ($now - $last >= $interval) ? 1 : 0;
}

# One best-effort keep-warm ping. The prefix is exactly the system prompt and
# history the run's last turn sent; the trailing message is tiny and the reply
# is ignored. On an Ollama provider the thinking level is kept too, because
# Ollama keys its cache slot by it; other providers cache by content and get no
# thinking spend. A failure is swallowed: a ping must never fail a run or become
# a step in its record.
sub coding_model_ping {
	my ($model, $system, $history, $thinking, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	return 0 unless defined $model && !ref $model && length $model;
	$system = (defined $system && !ref $system) ? "$system" : '';
	$history = (defined $history && !ref $history) ? "$history" : '';
	my @messages;
	push @messages, { role => 'system', content => $system } if length $system;
	push @messages, { role => 'user', content => $history } if length $history;
	push @messages, { role => 'user', content => 'ping' };
	my $provider = eval { &subs::ai_model_provider($model) } // '';
	my $slot = ($provider eq 'ollama' || $provider eq 'ollama_cloud' || $provider eq 'ollama_remote')
		? $thinking : '';
	$slot = (defined $slot && !ref $slot) ? "$slot" : '';
	my $why = (defined $opt->{'why'} && !ref $opt->{'why'}) ? "$opt->{'why'}" : '';
	my %ping_opt = (
		ping                 => 1,
		json                 => 1,
		num_predict          => 1,
		cache_note           => 'keep-warm ping' . (length $why ? ' (' . $why . ')' : ''),
		connect_timeout      => 3,
		inactivity_timeout   => 15,
		request_timeout      => 30,
		slot_wait            => 3,
	);
	$ping_opt{'run'} = $opt->{'run'} if defined $opt->{'run'} && length "$opt->{'run'}";
	$ping_opt{'privacy_scope'} = $opt->{'privacy_scope'}
		if defined $opt->{'privacy_scope'} && length "$opt->{'privacy_scope'}";
	my $ok = eval {
		# A keep-warm ping is silent: a transient failure must not be spoken aloud.
		no warnings 'once';
		local *subs::say_it = sub { 1 };
		my ($parts, $err) = &subs::ai_chat_parts_with_fallback(
			$model, '', \@messages, $slot, 'coding_assistant', \%ping_opt);
		$err ? 0 : 1;
	};
	return ($ok && !$@) ? 1 : 0;
}

# Add one turn's trim to the run's counters. Pure: it returns a new hash, so a
# test can prove what a trim counts without running a job. `full_chars` is the
# run stream that would have been sent and `sent_chars` what the window sent;
# the difference is the characters this turn did not pay for. The token figure
# follows from the whole running total, so it cannot drift from the char count.
sub coding_window_trim_note {
	my ($trim, $full_chars, $sent_chars) = @_;
	$trim = {} unless ref $trim eq 'HASH';
	$full_chars = 0 unless defined $full_chars && !ref $full_chars && $full_chars =~ /^\d+$/;
	$sent_chars = 0 unless defined $sent_chars && !ref $sent_chars && $sent_chars =~ /^\d+$/;
	my $saved = $full_chars - $sent_chars;
	$saved = 0 if $saved < 0;
	my $chars = ($trim->{'chars_elided'} // 0) + $saved;
	return {
		trims        => ($trim->{'trims'} // 0) + 1,
		chars_elided => $chars,
		tokens_saved => int($chars / $coding_window_estimate_chars),
	};
}

# What one action asked for, in a line: the verb and its target. `command` and
# `task` are here because a run and an agent step name their work there, not in
# a path.
sub coding_window_label {
	my ($action) = @_;
	$action = {} unless ref $action eq 'HASH';
	my $verb = $action->{'action'} // '';
	my $detail = $action->{'path'} // $action->{'name'} // $action->{'pattern'}
		// $action->{'app'} // $action->{'query'} // $action->{'command'}
		// $action->{'task'} // '';
	$detail = join(', ', @{ $action->{'paths'} }) if ref $detail eq 'ARRAY';
	$detail = "$detail";
	$detail =~ s/\s+/ /g;
	$detail = substr($detail, 0, 100) if length($detail) > 100;
	return length($verb) ? (length($detail) ? "$verb $detail" : $verb) : ($detail || 'a step');
}

# One old turn as a single line: what was tried, and the first of its answer.
# A batch is named by its items rather than as an opaque verb.
sub coding_window_summary {
	my ($action_line, $observation) = @_;
	my $json = defined $action_line ? "$action_line" : '';
	$json =~ s/^ACTION:\s*//;
	my $action = eval { decode_json($json) };
	$action = {} unless ref $action eq 'HASH';
	my $what = '';
	if (ref $action->{'actions'} eq 'ARRAY' && scalar @{ $action->{'actions'} }) {
		$what = 'batch of ' . scalar(@{ $action->{'actions'} }) . ': '
			. join('; ', map { &coding_window_label($_) } @{ $action->{'actions'} });
	}
	else { $what = &coding_window_label($action); }
	$what = substr($what, 0, 160) . '...' if length($what) > 160;
	my $said = defined $observation ? "$observation" : '';
	$said =~ s/\x00//g;
	$said =~ s/\s+/ /g;
	$said =~ s/^\s+|\s+$//g;
	$said = substr($said, 0, $coding_window_summary_bytes) . '...'
		if length($said) > $coding_window_summary_bytes;
	$said = '(no output)' unless length $said;
	return "STEP (elided): $what -> $said";
}

# One turn's observation, bounded before it joins the window. A read can carry
# a whole file; the model only needs enough of it to decide the next move, and
# the whole answer is on disk. Keep the head and the tail (the tail carries the
# error, the last line, or the match the model is looking for) and say how to
# get the rest. Pure.
sub coding_window_turn {
	my ($full) = @_;
	$full = defined $full ? "$full" : '';
	return $full unless length($full) > $coding_window_observation;
	my $marker = "\nOBSERVATION: ";
	my $at = rindex($full, $marker);
	return $full if $at < 0;
	my $head = substr($full, 0, $at);
	my $obs = substr($full, $at + length($marker));
	my $keep = $coding_window_observation;
	my $half = int(($keep - 90) / 2);
	$half = 0 if $half < 0;
	my $note = "\n... [observation trimmed to $keep chars; the run record has it whole - re-read a narrower range for the rest]\n";
	my $tail = $half > 0 ? substr($obs, -$half) : '';
	my $body = substr($obs, 0, $half) . $note . $tail;
	return $head . $marker . $body;
}

# The lines a run sends as its history, and the thread count that history
# carries. With a window carried from the previous run (AgentStore keeps the
# text under database/coding-runs/windows), the run starts from that text and
# appends only the thread turns saved since `turns`, so its request extends the
# last one: the provider's prefix cache reaches the prior pass and the
# observations it gathered are still in the prompt. Without one - a first run,
# a compacted or forgotten thread, or a window more than 40 turns behind - it
# falls back to the recent thread, as before. The task is appended last either
# way; the returned count is the thread size after the caller saves it, which is
# what the next run's window cursor will be, and the last flag says whether the
# carried window was used (only then does its slot apply).
sub coding_thread_lines {
	my ($carried, $remembered, $task) = @_;
	$task = '' unless defined $task && !ref $task;
	my @thread = ref $remembered eq 'ARRAY' ? @{$remembered} : ();
	my $count = scalar @thread;
	my $from = $count > 40 ? $count - 40 : 0;
	my $base = '';
	my $used = 0;
	if (ref $carried eq 'HASH'
		&& defined $carried->{'text'} && !ref $carried->{'text'} && length $carried->{'text'}
		&& defined $carried->{'turns'} && !ref $carried->{'turns'} && "$carried->{'turns'}" =~ /^\d+$/) {
		my $at = $carried->{'turns'} + 0;
		# A compacted or forgotten thread is shorter than the window records, so
		# the window belongs to a history that no longer exists. A window more
		# than 40 turns behind is not worth carrying either: the run rebuilds
		# from the recent thread instead of replaying a stale one.
		if ($at <= $count && $count - $at <= 40) {
			$from = $at;
			$base = $carried->{'text'};
			$used = 1;
		}
	}
	# Prefer the logical records saved beside the text: an observation may hold
	# a source line that starts with "ACTION: ", and re-splitting the text on
	# newlines would misread it as the start of a step on the next pass. A
	# window from before records were kept still falls back to the split.
	my @lines = (ref $carried eq 'HASH' && ref $carried->{'lines'} eq 'ARRAY' && $used)
		? @{ $carried->{'lines'} }
		: (length $base ? split(/\n/, $base) : ());
	foreach my $m ( @thread[ $from .. $#thread ] ) {
		next unless ref $m eq 'HASH';
		next unless defined $m->{'content'} && length $m->{'content'};
		push @lines, (($m->{'role'} || 'user') eq 'user' ? 'USER: ' : 'AGENT: ') . $m->{'content'};
	}
	push @lines, 'USER: ' . $task;
	push @lines, 'TASK: ' . $task;
	return (\@lines, $count + 1, $used);
}

# The model window from the run's line stream. Returns { text, chars, full_chars,
# steps, keep_from, elided, omitted, capped, trimmed }. `cap` may be overridden
# for a test; `keep_from` carries the first turn still sent whole across calls;
# `protect` is a list of turn indexes kept verbatim while the cap allows them
# (the turns that staged a command for the person's yes). The newest turn is
# always sent, but its observation is bounded by $coding_window_observation,
# because it is the answer the next turn reads and a single file dump must not
# dominate the call. The thread/task head is bounded by half the window, so a
# known model window keeps the whole thread and the 60,000-character fallback
# still bounds an unknown one. `full_chars` is the stream that would have been
# sent without a window, so a caller can count what a trim saved.
sub coding_model_window {
	my ($lines, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my @in = ref $lines eq 'ARRAY' ? @{$lines} : ();
	my $cap = defined $opt->{'cap'} ? $opt->{'cap'} + 0 : $coding_window_cap;
	$cap = 0 if $cap < 0;
	# The first turn the window still sends whole. The caller keeps the value
	# from one call to the next: while it does not move, the prompt is a strict
	# prefix of the next turn's prompt and a provider cache reaches all of it.
	my $keep_from = (defined $opt->{'keep_from'} && !ref $opt->{'keep_from'}
		&& "$opt->{'keep_from'}" =~ /^\d+$/) ? $opt->{'keep_from'} + 0 : 0;
	my %protect;
	foreach my $i ( ref $opt->{'protect'} eq 'ARRAY' ? @{ $opt->{'protect'} } : () ) {
		$protect{ $i + 0 } = 1 if defined $i && "$i" =~ /^\d+$/;
	}
	# A carried window already contains its elided-steps block. Left in the line
	# stream that block looks like part of the thread head, so the next pass both
	# drops it from the summary budget and re-summarises the body beside it:
	# on a small window that fills the cap and falls back to a trimmed tail,
	# rewriting the whole prefix on every follow-up run. Pull the marked block
	# out before splitting head from turns, and keep it in the summary zone.
	my $prefix_start = '===JAWNOS-ELIDED-PREFIX===';
	my $prefix_end = '===JAWNOS-END-ELIDED-PREFIX===';
	my @seq;
	my @carried_prefix;
	for (my $i = 0; $i <= $#in; $i++) {
		if ($in[$i] eq $prefix_start) {
			my $j = $i + 1;
			$j++ while $j <= $#in && $in[$j] ne $prefix_end;
			if ($j <= $#in) {
				push @carried_prefix, @in[ $i + 1 .. $j - 1 ];
				$i = $j;
				next;
			}
		}
		push @seq, $in[$i];
	}
	# Everything before the first ACTION is the thread and the task; each
	# ACTION and what follows it is one turn of this run.
	my @starts = grep { $seq[$_] =~ /^ACTION: / } 0 .. $#seq;
	# Windows written before the markers kept their summaries as unmarked lines
	# between the thread head and the first turn. Read those as the same block
	# once, so an upgrade does not replay them as thread history.
	if (!@carried_prefix && @starts) {
		my $legacy_at;
		for my $i ( 0 .. $starts[0] - 1 ) {
			if ($seq[$i] =~ /^(?:STEP \(elided\): |\(\d+ earlier steps? omitted from this window; the run record keeps them\)\z)/) {
				$legacy_at = $i;
				last;
			}
		}
		if (defined $legacy_at) {
			push @carried_prefix, splice(@seq, $legacy_at, $starts[0] - $legacy_at);
			@starts = grep { $seq[$_] =~ /^ACTION: / } 0 .. $#seq;
		}
	}
	my $first = @starts ? $starts[0] : scalar @seq;
	my @head = $first ? @seq[ 0 .. $first - 1 ] : ();
	my @groups;
	foreach my $i (0 .. $#starts) {
		my $end = $i < $#starts ? $starts[ $i + 1 ] - 1 : $#seq;
		push @groups, [ @seq[ $starts[$i] .. $end ] ];
	}
	my $n = scalar @groups;
	$keep_from = 0 if $keep_from < 0;
	$keep_from = $n if $keep_from > $n;
	# The task is the one line the window must never lose; a history long
	# enough to crowd the steps gives up its oldest turns instead. A carried
	# window puts the newest task after the steps it follows, not in the head,
	# so the newest TASK line anywhere in the stream is the one to keep.
	my $task_line = '';
	foreach my $l ( reverse @seq ) { if ($l =~ /^TASK: /) { $task_line = $l; last } }
	my @head_records = @head;
	my $head_text = join("\n", @head_records);
	my $head_room = int($cap / 2);
	if (length($head_text) > $head_room) {
		my (@kept, $len);
		$len = 0;
		foreach my $l ( reverse @head_records ) {
			$len += length($l) + 1;
			last if $len > $head_room;
			unshift @kept, $l;
		}
		@kept = ($task_line) if !@kept && length $task_line;
		@head_records = (
			'(older thread turns omitted from this window; the transcript keeps them)',
			@kept,
		);
		$head_text = join("\n", @head_records);
	}
	# The head and the elided block share half the window; the body gets the
	# rest. Counting them together is what guarantees a compaction can actually
	# get under the cap instead of filling both halves and tripping the fallback.
	my $prefix_budget = int($cap / 2);
	$prefix_budget = 12000 if $prefix_budget > 12000;
	$prefix_budget -= length($head_text);
	$prefix_budget = 0 if $prefix_budget < 0;
	my $wrapped_prefix_len = sub {
		my ($records) = @_;
		return 0 unless ref $records eq 'ARRAY' && @{$records};
		return length($prefix_start) + 1 + length(join("\n", @{$records}))
			+ 1 + length($prefix_end);
	};
	# A legacy block can predate the shared budget; keep the newest records that
	# fit once, rather than letting it push the body into the hard cap.
	if (&$wrapped_prefix_len(\@carried_prefix) > $prefix_budget && @carried_prefix) {
		my (@keep, $len);
		$len = 0;
		for my $l ( reverse @carried_prefix ) {
			last if $len + length($l) + 1 > $prefix_budget;
			unshift @keep, $l;
			$len += length($l) + 1;
		}
		@carried_prefix = @keep;
	}
	my $carried_block_len = &$wrapped_prefix_len(\@carried_prefix);
	# The one-line record of the turns before $keep_from. A protected turn (one
	# that staged a command for the person's yes) is sent whole here; the rest
	# are summaries. The block is stable while $keep_from is, which is what keeps
	# the prompt append-only between compactions. The carried block stays at the
	# front of it, unchanged, so a follow-up pass extends the previous window.
	my $prefix_for = sub {
		my ($upto) = @_;
		my $budget = $prefix_budget - $carried_block_len;
		$budget -= 160 if $upto > 0;
		$budget = 0 if $budget < 0;
		my (@out, $len, $summarised, $omitted);
		$len = 0;
		$summarised = 0;
		$omitted = 0;
		for (my $i = $upto - 1; $i >= 0; $i--) {
			my $line;
			if ($protect{$i}) {
				$line = &coding_window_turn(join("\n", @{ $groups[$i] }));
			}
			else {
				# A carried turn is one record holding ACTION, OBSERVATION and
				# NOTE on separate lines; the summary wants the action line and
				# the observation text, not a decode of the whole record.
				my $action_line = $groups[$i][0];
				$action_line =~ s/\n.*//s;
				my $observe = '';
				foreach my $l ( @{ $groups[$i] } ) {
					next unless defined $l;
					if ($l =~ /^OBSERVATION: (.*)$/s) { $observe = $1; last }
					if ($l =~ /(?:^|\n)OBSERVATION: (.*)$/s) { $observe = $1; last }
				}
				$line = &coding_window_summary($action_line, $observe);
				if ($len + length($line) + 1 > $budget) {
					$omitted++;
					next;
				}
			}
			unshift @out, $line;
			$len += length($line) + 1;
			$summarised++ unless $protect{$i};
		}
		my @footer;
		if ($omitted) {
			push @footer, "($omitted earlier step" . ($omitted == 1 ? '' : 's')
				. ' omitted from this window; the run record keeps them)';
		}
		my @records;
		if (@carried_prefix || @out || @footer) {
			push @records, $prefix_start;
			push @records, @carried_prefix;
			push @records, @out;
			push @records, @footer;
			push @records, $prefix_end;
		}
		my $text = join("\n", @records);
		return ($text, $summarised, $omitted, \@records);
	};
	my $render = sub {
		my ($from) = @_;
		my ($prefix, $summarised, $omitted, $prefix_records) = $prefix_for->($from);
		my (@body_records, $obs_trimmed);
		$obs_trimmed = 0;
		for (my $i = $from; $i < $n; $i++) {
			my $full = join("\n", @{ $groups[$i] });
			my $turn = &coding_window_turn($full);
			$obs_trimmed = 1 if length($turn) < length($full);
			push @body_records, $turn;
		}
		my @records;
		push @records, @head_records if length $head_text;
		push @records, @{$prefix_records};
		push @records, grep { defined $_ && length $_ } @body_records;
		my $text = join("\n", @records);
		return ($text, $summarised, $omitted, $obs_trimmed, \@records);
	};
	my ($text, $elided, $omitted, $obs_trimmed, $records) = $render->($keep_from);
	# Over budget: drop whole turns from the front until the window is back under
	# the low-water mark. Doing it in one batch (rather than one turn per call)
	# is what leaves a stretch of append-only calls before the next cache bust.
	# The newest turn is never dropped; if it alone overflows, the cap fallback
	# below keeps the task and its tail.
	if (length($text) > $cap && $keep_from < $n - 1) {
		my $low = int($cap * $coding_window_compact_ratio);
		$low = $cap if $low <= 0;
		my $next = $keep_from;
		for (my $i = $keep_from; $i < $n - 1; $i++) {
			my ($candidate) = $render->($i);
			$next = $i;
			last if length($candidate) <= $low;
		}
		$keep_from = $next;
		($text, $elided, $omitted, $obs_trimmed, $records) = $render->($keep_from);
	}
	my $capped = 0;
	if (length($text) > $cap) {
		# Last resort: a single step bigger than the cap, or a task line and a
		# history that together overflow. Keep the task and the newest tail.
		$capped = 1;
		my $room_left = $cap - length($task_line) - 60;
		$room_left = 0 if $room_left < 0;
		my $tail = $room_left > 0 ? substr($text, -$room_left) : '';
		$text = ($task_line ? "$task_line\n" : '') . '... [window trimmed to fit]' . "\n" . $tail;
		$text = substr($text, 0, $cap) if $cap > 0 && length($text) > $cap;
		# The tail is a byte slice, not record boundaries; carry it as plain
		# lines so the next pass reads it the old way.
		@$records = split(/\n/, $text);
	}
	return {
		text    => $text,
		lines   => $records,
		chars   => length $text,
		full_chars => length join("\n", @in),
		steps   => $n,
		keep_from => $keep_from,
		elided  => $elided,
		omitted => $omitted,
		capped  => $capped,
		trimmed => ($keep_from || $elided || $omitted || $capped || $obs_trimmed) ? 1 : 0,
	};
}

sub coding_step_view {
	my ($observation) = @_;
	my $text = defined $observation ? "$observation" : '';
	$text =~ s/\x00//g;
	if (length $text > $coding_step_view_bytes) {
		$text = substr($text, 0, $coding_step_view_bytes) . '…';
	}
	return $text;
}

sub coding_reasoning_view {
	my ($text) = @_;
	$text = defined $text ? "$text" : '';
	$text =~ s/\x00//g;
	if (length $text > $coding_reasoning_view_bytes) {
		$text = substr($text, 0, $coding_reasoning_view_bytes) . '…';
	}
	return $text;
}

# A child's tool vocabulary: the read-phase investigation and check verbs,
# plus run; write is deliberately not here: it is allowed only when the child
# was given write scope and the path is inside one of its own allowed paths
# (coding_child_write_ok). The access-gated verbs (sql, web_search, web_fetch,
# terminal, screen, webui) and the shipping verbs are the parent's alone.
sub coding_child_allowed {
	my ($action) = @_;
	$action = '' unless defined $action;
	return 1 if $action eq 'list' || $action eq 'read' || $action eq 'grep'
		|| $action eq 'git' || $action eq 'tests_for' || $action eq 'test'
		|| $action eq 'locate' || $action eq 'help' || $action eq 'semantic'
		|| $action eq 'run' || $action eq 'say' || $action eq 'done'
		|| $action eq 'agent';
	return 0;
}

# A child may run checks and read-only commands, but the buttons that ship or
# tear the house down are the parent's alone. `run` otherwise reaches every
# `perl scripts/*`, restart.pl and manager_killer.pl included.
sub coding_child_run_ok {
	my ($command) = @_;
	my $c = defined $command ? "$command" : '';
	$c =~ s/^\s+|\s+$//g;
	return 0 if $c =~ m{\bgit\s+(?:commit|push|checkout|reset|clean|branch|tag|merge|rebase)\b};
	# A path can be spelled scripts/./restart.pl or ./scripts//x.pl: judge the
	# basename of every word, so no spelling reaches a shipping script.
	for my $word (split /\s+/, $c) {
		(my $base = $word) =~ s{.*/}{};
		return 0 if $base =~ /^(?:restart|manager_killer|app_build|app_publish|git_bootstrap_update|git_peer_update|version_bump|land_enqueue|land_promote|agent_land)\.pl$/;
	}
	return 1;
}

# $max children per run (the configured cap by default), and a child at or
# below $coding_child_depth may not start one of its own. A max of 0 refuses
# every child.
sub coding_child_limit_ok {
	my ($depth, $count, $max) = @_;
	$depth = 0 unless defined $depth;
	$count = 0 unless defined $count;
	$max = &coding_child_max_setting() unless defined $max;
	return 0 if $depth > $coding_child_depth;
	return 0 if $count >= $max;
	return 1;
}

# The real path of $abs, resolving symlinks in the part that already exists. A
# path that does not exist yet is resolved through its deepest existing ancestor,
# so a guard can answer for a file the agent is about to create. Empty when the
# path cannot be resolved at all.
sub coding_real_path {
	my $abs = defined $_[0] ? "$_[0]" : '';
	return '' unless length $abs;
	my @rest;
	my $p = $abs;
	$p =~ s{/+$}{} unless $p eq '/';
	while (1) {
		my $real = Cwd::abs_path($p);
		if (defined $real && length $real) {
			return @rest ? "$real/" . join('/', @rest) : $real;
		}
		last if $p eq '/' || $p eq '.';
		my ($base) = $p =~ m{([^/]+)$};
		last unless defined $base && length $base;
		unshift @rest, $base;
		$p =~ s{/[^/]+$}{};
		$p = '/' unless length $p;
	}
	return '';
}

# The same normalisation the repo guard uses (drop a leading ./ or /, and a
# trailing /), kept in one place so a path is compared one way everywhere. A
# scope written as ./ or / means the repo root, not nothing.
sub coding_child_norm_path {
	my $in = defined $_[0] ? "$_[0]" : '';
	my $p = $in;
	$p =~ s{^\./+}{};
	$p =~ s{^/+}{};
	$p =~ s{/+$}{};
	return '.' if !length $p && length $in;
	return $p;
}

# Is $path a write the child may make? Both sides are normalised the way
# Manager::coding_rel does it (drop a leading ./ or /), then the path must sit
# under one of the allowed paths and must not be one of the things no subagent
# may touch, even when its scope nominally covers them.
sub coding_child_write_ok {
	my ($path, $paths) = @_;
	return 0 unless ref $paths eq 'ARRAY' && scalar @{$paths};
	my $rel = &coding_child_norm_path($path);
	return 0 unless length $rel;
	return 0 if $rel =~ m{(^|/)\.\.(/|$)};
	return 0 if $rel =~ m{[\x00-\x1f"`\\]};
	my @deny = qw(.git .secrets .president voices VERSION database releases desktop/mkosi config.json);
	foreach my $d (@deny) {
		return 0 if $rel eq $d || index($rel, "$d/") == 0;
	}
	# the one file in the scratch folder that must never be overwritten
	return 0 if $rel eq '.shots/ticket.txt';
	# The name is not the file: a symlink inside the repo can point anywhere.
	# Judge the file it really names, and refuse it when that is out of the repo.
	my $repo = &subs::coding_repo();
	my $repo_real = (defined $repo && length $repo) ? &coding_real_path($repo) : '';
	my $full_real = $repo_real ? &coding_real_path("$repo/$rel") : '';
	if ($repo_real && length $full_real) {
		return 0 unless $full_real eq $repo_real || index($full_real, "$repo_real/") == 0;
	}
	foreach my $allowed (@{$paths}) {
		my $dir = &coding_child_norm_path($allowed);
		next unless length $dir;
		next if $dir =~ m{(^|/)\.\.(/|$)};
		return 1 if $dir eq '.';
		next unless $rel eq $dir || index($rel, "$dir/") == 0;
		# the string says yes; the folder it really names must say yes too
		next unless $repo_real && length $full_real;
		my $dir_real = &coding_real_path("$repo/$dir");
		next unless length $dir_real;
		return 1 if $full_real eq $dir_real || index($full_real, "$dir_real/") == 0;
		return 0;
	}
	return 0;
}

# A child's last word is sometimes the action object itself (the model quotes
# the JSON back), and a display that shows {"action":"done",...} under the
# parent's step is noise. Peel up to two layers of an action-shaped object and
# return its text; prose is returned unchanged.
sub coding_unwrap_final {
	my ($text) = @_;
	my $out = defined $text ? "$text" : '';
	for (1 .. 2) {
		my $obj = eval { decode_json($out) };
		last unless ref $obj eq 'HASH' && defined $obj->{'text'} && length $obj->{'text'};
		$out = "$obj->{'text'}";
	}
	$out =~ s/^\s+|\s+$//g;
	return $out;
}

# A subagent's thread name, shown in its card header: the task trimmed to one
# line, or the numbered fallback when a task is blank.
sub coding_child_name {
	my ($task, $slot) = @_;
	my $name = defined $task ? "$task" : '';
	$name =~ s/\s+/ /g;
	$name =~ s/^\s+|\s+$//g;
	$name = substr($name, 0, 80) . '…' if length($name) > 80;
	return length($name) ? $name : ('subagent ' . ((defined $slot && "$slot" =~ /^\d+$/) ? $slot + 1 : 1));
}

# Ask one child of a batch to stop: the flag is its own setting so a sibling's
# snapshot save cannot lose it, and the child's own loop (and the parent's fork
# loop) checks it between steps.
sub coding_child_cancel {
	my ($run, $slot) = @_;
	return 0 unless defined $run && "$run" =~ /^[0-9]+$/;
	return 0 unless defined $slot && "$slot" =~ /^[0-9]+$/;
	&subs::setting_setter({
		app     => '__president',
		setting => 'coding_child_cancel_' . $run . '_' . $slot,
		value   => &subs::rightNow(),
	});
	return 1;
}

sub coding_child_cancel_requested {
	my ($run, $slot) = @_;
	return 0 unless defined $run && "$run" =~ /^[0-9]+$/;
	return 0 unless defined $slot && "$slot" =~ /^[0-9]+$/;
	my $v = eval { &subs::setting_grabber({ app => '__president', setting => 'coding_child_cancel_' . $run . '_' . $slot }) };
	return (defined $v && "$v" =~ /^[0-9]+$/ && $v > 0) ? 1 : 0;
}

# A slot number is reused by the next batch or the next single child in the
# same run; clear the old Stop before a new child takes the slot.
sub coding_child_cancel_clear {
	my ($run, $slot) = @_;
	return 0 unless defined $run && "$run" =~ /^[0-9]+$/;
	return 0 unless defined $slot && "$slot" =~ /^[0-9]+$/;
	eval { &subs::setting_deleter({ app => '__president', setting => 'coding_child_cancel_' . $run . '_' . $slot }) };
	return 1;
}

# Run one child loop for an `agent` action. It is handed no parent transcript
# and no sink, so its tokens and its view stay small; it can only answer with
# the checked toolset, and write only inside the paths it was given. A failure
# is recorded on the child, never thrown at the parent.
sub coding_run_subagent {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $child_t0 = Time::HiRes::time();
	my $action = ref $opt->{'action'} eq 'HASH' ? $opt->{'action'} : {};
	my $task = $action->{'task'} // '';
	$task = "$task";
	my $scope = lc($action->{'scope'} // 'read');
	$scope = 'read' unless $scope eq 'write';
	my @paths = ref $action->{'paths'} eq 'ARRAY' ? @{$action->{'paths'}} : ();
	my $record = {
		task    => $task,
		name    => &coding_child_name($task, ($opt->{'slot'} // 0)),
		model   => ($opt->{'model'} // ''),
		scope   => $scope,
		paths   => [ @paths ],
		steps   => [],
		started => &subs::rightNow(),
	};
	my $depth = $opt->{'depth'} // 0;
	my $tree_left = defined $opt->{'tree_left'} ? $opt->{'tree_left'} + 0 : $coding_child_tree_max;
	my $child_slot = ($opt->{'slot'} // 0);
	my $child_run = $opt->{'run'};
	&coding_child_cancel_clear($child_run, $child_slot) if defined $child_run && $depth == 0;
	my $count = $opt->{'count'} // 0;
	my $max = $opt->{'max'};
	$max = &coding_child_max_setting() unless defined $max;
	unless (&coding_child_limit_ok($depth, $count, $max)) {
		$record->{'error'} = $depth > $coding_child_depth
			? 'a subagent at the deepest level (' . $coding_child_depth . ') may not start another subagent'
			: "this run has already used its $max subagents";
		$record->{'ms'} = int((Time::HiRes::time() - $child_t0) * 1000);
		return $record;
	}
	if ($scope eq 'write') {
		my @given = grep { defined $_ && length "$_" } @paths;
		unless (@given) {
			$record->{'error'} = 'write scope needs a non-empty paths list';
			$record->{'ms'} = int((Time::HiRes::time() - $child_t0) * 1000);
			return $record;
		}
	}
	my %touched;
	# The child's generation time comes back with its record, so the parent's
	# tok/s counts the subagent calls that spent the run's tokens too (a forked
	# child cannot write the parent's snapshot).
	my $model_ms = 0;
	my $child_last_warm = Time::HiRes::time();
	my $child_turns = &coding_child_turns_setting();
	eval {
		my $timed_model = sub {
			my $t0 = Time::HiRes::time();
			my ($p, $e) = &subs::ai_chat_parts_with_fallback(@_);
			$child_last_warm = Time::HiRes::time();
			$model_ms += int((Time::HiRes::time() - $t0) * 1000);
			return ($p, $e);
		};
		my $child_tail = "\n\nYou are a subagent. Do only the task below. Do not bump, commit, push or restart." . ($depth < $coding_child_depth ? '' : ' Do not ask for another agent: you are at the deepest level (' . $coding_child_depth . ').') . ' Read what you need. When done, reply with done and a short summary.'
			# The prompt above is the parent's: its tool list and finishing
			# routine promise verbs a child may not send, and a refusal burns
			# one of its few turns. State the child's real vocabulary here,
			# overriding the list, so nothing it sends is refused for scope.
			. " Your verbs, overriding the list and rules above: list, read, grep, git, tests_for, test, locate, help, semantic, run, say and done"
			. ($depth < $coding_child_depth ? ', plus agent for a nested subagent (you are level ' . ($depth + 1) . '; up to ' . $coding_child_depth . ' levels)' : '')
			. ($scope eq 'write'
				? ', plus patch and write only inside ALLOWED PATHS (every hunk path too)'
				: '')
			. ". Batch the read-only ones (list, read, grep, git, tests_for, test, locate, help, semantic) up to 6 as one actions object, when several independent reads are needed. Every other verb above (sql, web_search, web_fetch, terminal, screen, webui, bump, commit, push, restart, learn, and patch/write in read scope) will be refused, and the bump/commit/land finishing routine is the parent's, not yours.";
		# A child gets the same stable head as the run: the full protocols on every
		# call, so its prompt is append-only and the provider cache holds it.
		# The child shares the run's phase so a read-only task's subagents do
		# not build (and pay for) the write-phase tool list and rules. When the
		# parent passes its exact system prompt, the child uses it byte for byte
		# (the child tail moves to the first user message below): the whole head
		# is then a cache hit against the parent's last call, not just the base
		# before the parent's own subagent note.
		my $system_full = (defined $opt->{'system'} && !ref $opt->{'system'} && length $opt->{'system'})
			? $opt->{'system'}
			: &Manager::coding_system_prompt($opt->{'conversation'}, { phase => $opt->{'phase'} });
		my $prompt = 'PARENT TASK: ' . ($opt->{'parent_task'} // '') . "\n"
			. 'SUBAGENT TASK: ' . $task . "\n"
			. 'SCOPE: ' . $scope . "\n"
			. 'ALLOWED PATHS: ' . (@paths ? join(', ', map { "$_" } @paths) : '(any in the repo; read only)')
			. $child_tail;
		my @lines = ($prompt);
		my ($child_keep_system, $child_keep_history, $child_keep_thinking) = ($system_full, '', '');
		# The provider's own ping interval (0 disables pings for this provider).
		my $child_ping_seconds = eval { &subs::ai_model_ping_seconds($opt->{'model'}) };
		$child_ping_seconds = $coding_ping_seconds
			unless defined $child_ping_seconds && $child_ping_seconds =~ /^\d+$/;
		my $child_ping = sub {
			my ($why, $force) = @_;
			$why = defined $why && !ref $why ? "$why" : '';
			return 0 if $child_ping_seconds <= 0;
			return 0 unless length $child_keep_history || length $child_keep_system;
			my $now = Time::HiRes::time();
			return 0 if !$force && !&coding_ping_due($child_last_warm, $now, $child_ping_seconds);
			$child_last_warm = $now;
			return &coding_model_ping($opt->{'model'}, $child_keep_system, $child_keep_history,
				$child_keep_thinking, { run => $opt->{'run'}, why => $why, privacy_scope => $opt->{'privacy_scope'} });
		};
		my $turns = 0;
		my $child_parse_fail_streak = 0;
		my $child_force_no_thinking = 0;
		my $last_act;
		my %child_think_state;
		# A write-scope child has the same survey guardrail as a write run: a
		# streak of read-only turns past the hard limit is refused until it writes.
		# A read-scope child is an investigation (research): told its count, never
		# refused a read.
		my ($child_survey_soft, $child_survey_hard) = &coding_survey_limits($opt->{'conversation'});
		my $child_read_streak = 0;
		# A child's window is sized the same way: the role's context, less its
		# own system prompt and the output budget. Its stream is short (the
		# child turn budget above), so this mostly matters on a small local window.
		my $window_cap = &coding_window_cap_for($opt->{'model'}, length $system_full, $opt->{'thinking'});
		my $window_keep_from = 0;
		my ($batch_bounced, $batch_seen) = (0, 0);
		my $parent = $opt->{'parent_pid'} || 0;
		my $child_last_thinking;
		while ($turns++ < $child_turns) {
			# A child outlives nothing: if the process that started it is gone,
			# it must not keep writing to the tree for a run nobody is watching.
			die "the parent process is gone\n" if $parent && !kill(0, $parent);
			if (&coding_child_cancel_requested($child_run, $child_slot)) {
				$record->{'error'} = 'stopped at your request';
				$record->{'final'} = 'Stopped at your request.';
				$record->{'stopped'} = 1;
				last;
			}
			my $empty_retry = 0;
			my $parse_retry = 0;
			my $system = $system_full;
			my $window_now = sub {
				my $w = &coding_model_window(\@lines, { cap => $window_cap, keep_from => $window_keep_from });
				$window_keep_from = $w->{'keep_from'} if defined $w->{'keep_from'};
				return $w;
			};
			my $child_thinking = &coding_thinking_for_turn($opt->{'thinking'}, $last_act, 0, 1, \%child_think_state);
			$child_thinking = '' if $child_force_no_thinking;
			my $child_cache_note = $turns == 1 ? 'subagent first call'
				: (defined $child_last_thinking && $child_thinking ne $child_last_thinking
					? 'subagent thinking slot change' : 'subagent next turn');
			$child_last_thinking = $child_thinking;
			my $child_call_win = $window_now->();
			$child_keep_system = $system;
			$child_keep_history = $child_call_win->{'text'};
			$child_keep_thinking = $child_thinking;
			my $child_survey_note = $scope eq 'write'
				? &coding_survey_note($child_read_streak, $child_survey_soft, $child_survey_hard) : '';
			my $child_survey_prefix = length $child_survey_note ? $child_survey_note . "\n\n" : '';
			my ($parts, $err) = $timed_model->(
				$opt->{'model'}, $opt->{'fallback'},
				[ { role => 'system', content => $system },
				  { role => 'user', content => $child_call_win->{'text'} },
				  { role => 'user', content => $child_survey_prefix . "Reply with one actions-batch of every independent read you need next (up to 6 read-only actions your tool list lets you batch). Send a single action only when exactly one read is needed, or when the action spawns an agent or ends the turn (say/done) - those always go alone. write, patch, test, run and terminal commands may batch: they run in order, each still checked (a destructive terminal still waits for its yes unless the thread auto-approves), and if any item is refused the batch's writes roll back.\n\n" . &coding_turn_note($turns, $child_turns) . "\n" . &coding_time_line() } ],
				$child_thinking, 'coding_assistant', { run => $opt->{'run'}, json => 1, cache_note => $child_cache_note, privacy_scope => $opt->{'privacy_scope'} }
			);
			my $text = &subs::ai_parts_text($parts, 'text');
			my $reasoning = &subs::ai_parts_text($parts, 'reasoning');
			my $first_reasoning = $reasoning;
			if (($err || !defined $text || !length $text) && !$empty_retry) {
				$empty_retry = 1;
				push @lines, 'INSTRUCTION: The previous reply contained no JSON action. Reply with the single next JSON action object now, and nothing else.';
				my $retry_win = $window_now->();
				$child_keep_system = $system;
				$child_keep_history = $retry_win->{'text'};
				$child_keep_thinking = '';
				($parts, $err) = $timed_model->(
					$opt->{'model'}, $opt->{'fallback'},
					[ { role => 'system', content => $system },
					  { role => 'user', content => $retry_win->{'text'} },
					  { role => 'user', content => $child_survey_prefix . "Reply with one actions-batch of every independent read you need next (up to 6 read-only actions your tool list lets you batch). Send a single action only when exactly one read is needed, or when the action spawns an agent or ends the turn (say/done) - those always go alone. write, patch, test, run and terminal commands may batch: they run in order, each still checked (a destructive terminal still waits for its yes unless the thread auto-approves), and if any item is refused the batch's writes roll back.\n\n" . &coding_turn_note($turns, $child_turns) . "\n" . &coding_time_line() } ],
					'', 'coding_assistant', { run => $opt->{'run'}, json => 1, num_predict => 16384, cache_note => 'subagent retry (thinking off, raised output)', privacy_scope => $opt->{'privacy_scope'} }
				);
				$text = &subs::ai_parts_text($parts, 'text');
				$reasoning = &subs::ai_parts_text($parts, 'reasoning');
				$reasoning = $first_reasoning if !length $reasoning;
			}
			if ($err || !defined $text || !length $text) {
				die(($err || 'the model returned nothing') . "\n");
			}
			# The parent's live tree sees each turn as it lands. Both callbacks are
			# wrapped: a broken writer must never fail the child's own work.
			if (ref $opt->{'on_delta'} eq 'CODE') {
				eval { $opt->{'on_delta'}->('reasoning', $reasoning) } if length $reasoning;
				eval { $opt->{'on_delta'}->('text', $text) } if length $text;
			}
			my $act = &coding_parse_action($text);
			# A cut-off action is not the child's answer. Retry once without thinking
			# and with the raised 16384-token budget, so the fragment is never
			# recorded as the final word nor cut off at the same ceiling again.
			if (!$act && !$parse_retry && &coding_looks_like_action($text)) {
				$parse_retry = 1;
				push @lines, 'INSTRUCTION: Your previous reply was not one complete JSON action object. Do not use XML or tool-call tags. Reply with exactly one complete action object (a batch of read-only actions counts as one), on one line, and nothing else.';
				my $retry_win = $window_now->();
				$child_keep_system = $system;
				$child_keep_history = $retry_win->{'text'};
				$child_keep_thinking = '';
				($parts, $err) = $timed_model->(
					$opt->{'model'}, $opt->{'fallback'},
					[ { role => 'system', content => $system },
					  { role => 'user', content => $retry_win->{'text'} },
					  { role => 'user', content => $child_survey_prefix . "Reply with one actions-batch of every independent read you need next (up to 6 read-only actions your tool list lets you batch). Send a single action only when exactly one read is needed, or when the action spawns an agent or ends the turn (say/done) - those always go alone. write, patch, test, run and terminal commands may batch: they run in order, each still checked (a destructive terminal still waits for its yes unless the thread auto-approves), and if any item is refused the batch's writes roll back.\n\n" . &coding_turn_note($turns, $child_turns) . "\n" . &coding_time_line() } ],
					'', 'coding_assistant', { run => $opt->{'run'}, json => 1, num_predict => 16384, cache_note => 'subagent retry (thinking off, raised output)', privacy_scope => $opt->{'privacy_scope'} }
				);
				$text = &subs::ai_parts_text($parts, 'text');
				$reasoning = &subs::ai_parts_text($parts, 'reasoning');
				$reasoning = $first_reasoning if !length $reasoning;
				$act = &coding_parse_action($text) unless $err || !defined $text || !length $text;
			}
			unless ($act) {
				# Invalid JSON does not stop the child's thread: its own reply goes
				# into the history, it is told what went wrong, and it gets another
				# turn to land one action object. On the last turn the record
				# itself fails, so the parent sees a failed child, not an exception.
				if (&coding_looks_like_action($text)) {
					push @lines, 'ACTION: ' . $text;
					push @lines, 'OBSERVATION: Your reply was not valid JSON, so no action ran (' . ($err || 'the reply was not one complete action object') . '). Reply with exactly one complete action object (a batch of read-only actions counts as one), on one line, and nothing else.';
					$child_parse_fail_streak++;
					$child_force_no_thinking = 1 if $child_parse_fail_streak >= 2;
					if ($turns < $child_turns) {
						eval { $opt->{'on_delta'}->('text', '') } if ref $opt->{'on_delta'} eq 'CODE';
						next;
					}
					$record->{'error'} = ($err || 'the model returned an incomplete JSON action');
					$record->{'final'} = '';
					last;
				}
				$record->{'final'} = &coding_unwrap_final($text);
				last;
			}
			$child_parse_fail_streak = 0;
			$child_force_no_thinking = 0;
			my $verb = $act->{'action'} // '';
			# say and done are the child's answer, not another tool step; that
			# keeps its record to the work it actually did.
			if ($verb eq 'done' || $verb eq 'say') {
				$record->{'final'} = &coding_unwrap_final($act->{'text'} // '');
				last;
			}
			my $obs;
			my @batch_steps;
			my $child_survey_refused = '';
			if ($scope eq 'write' && $child_read_streak >= $child_survey_hard
				&& &coding_action_read_only($act)) {
				$child_survey_refused = "refused: the survey budget is spent ($child_read_streak turns without a write). Read-only actions are closed for this task; write or patch with what you have, or reply done and say what is still missing.";
			}
			my $bounce = length $child_survey_refused ? '' : &coding_batch_bounce($act, 1, $batch_bounced, $batch_seen);
			if (length $child_survey_refused) {
				$obs = $child_survey_refused;
			}
			elsif (length $bounce) {
				$batch_bounced = 1;
				$obs = $bounce;
			}
			elsif (defined $act->{'actions'}) {
				# A child's batch is the list/read pair it may already use: its
				# its turns go further when three files arrive in one answer.
				my ($batch_list, $batch_err) = &coding_batch_validate($act, 1);
				if (defined $batch_err) {
					$obs = 'refused: ' . $batch_err;
				}
				else {
					my @items;
					foreach my $batch_idx (0 .. $#{$batch_list}) {
						my $sub = $batch_list->[$batch_idx];
						my $sobs = &Manager::coding_execute(undef, $sub, \%touched, { ping => $child_ping, run => $opt->{'run'}, privacy_scope => $opt->{'privacy_scope'} });
						push @items, { action => $sub, obs => (defined $sobs ? $sobs : '') };
						# Labelled like the combined answer the model sees, so the
						# stored step itself shows it rode in a batch - unlabelled,
						# batch items persisted as ordinary single steps and the
						# batching read as not taken.
						push @batch_steps, { action => $sub, observation => '[' . ($batch_idx + 1) . '/' . scalar(@{$batch_list}) . '] ' . &coding_batch_label($sub) . "\n" . &coding_step_view($sobs) };
					}
					$obs = &coding_batch_combine(\@items);
					$batch_seen = 1 if @{$batch_list} >= 2;
				}
			}
			elsif ($verb eq 'agent') {
				$obs = &coding_child_agent($act, $opt, $depth, $tree_left, \%touched, \$model_ms);
			}
			elsif (($verb eq 'write' || $verb eq 'patch') && $scope eq 'write') {
				# Every path the patch will write, not just the top-level one:
				# a multi-hunk patch may name a path per hunk, and checking
				# only the top path let a hunk land outside the child's scope.
				my @check_paths = ($act->{'path'});
				if (ref $act->{'patches'} eq 'ARRAY') {
					push @check_paths, map {
						(ref $_ eq 'HASH' && defined $_->{'path'}) ? $_->{'path'} : $act->{'path'}
					} @{ $act->{'patches'} };
				}
				my $write_ok = 1;
				foreach my $p (@check_paths) {
					$write_ok = 0 unless &coding_child_write_ok($p, \@paths);
				}
				$obs = $write_ok
					? &Manager::coding_execute(undef, $act, \%touched, { ping => $child_ping, run => $opt->{'run'}, privacy_scope => $opt->{'privacy_scope'} })
					: 'refused: that path is not one of this subagent\'s allowed paths';
			}
			elsif ($verb eq 'write' || $verb eq 'patch') {
				$obs = 'refused: this subagent is read-only; it may not write or patch';
			}
			elsif (&coding_child_allowed($verb)) {
				if ($verb eq 'run' && !&coding_child_run_ok($act->{'command'})) {
					$obs = 'refused: a subagent may not ship or restart the tree';
				}
				else { $obs = &Manager::coding_execute(undef, $act, \%touched, { ping => $child_ping, run => $opt->{'run'}, privacy_scope => $opt->{'privacy_scope'} }); }
			}
			else {
				$obs = 'refused: a subagent may not ' . ($verb || 'do that')
					. '; it may list, read, grep, git, tests_for, test, locate, help, semantic, run, agent, say and done'
					. ($scope eq 'write' ? ', and write or patch inside its allowed paths' : '');
			}
			if (@batch_steps) {
				my $first = 1;
				foreach my $step (@batch_steps) {
					$step->{'reasoning'} = &coding_reasoning_view($reasoning) if $first && length $reasoning;
					$first = 0;
					push @{$record->{'steps'}}, $step;
					if (ref $opt->{'on_step'} eq 'CODE') { eval { $opt->{'on_step'}->($step) } }
				}
			}
			else {
				my $step = { action => $act, observation => &coding_step_view($obs) };
				$step->{'reasoning'} = &coding_reasoning_view($reasoning) if length $reasoning;
				push @{$record->{'steps'}}, $step;
				if (ref $opt->{'on_step'} eq 'CODE') { eval { $opt->{'on_step'}->($step) } }
			}
			push @lines, 'ACTION: ' . encode_json($act);
			push @lines, 'OBSERVATION: ' . (defined $obs ? $obs : '');
			my $child_digest = &coding_reasoning_digest($reasoning);
			push @lines, 'NOTE: ' . $child_digest if length $child_digest;
			$child_read_streak = &coding_survey_streak($child_read_streak, $act, length $child_survey_refused ? 1 : 0, $obs)
				if $scope eq 'write';
			$last_act = $act;
		}
		1;
	};
	if ($@) {
		my $err = $@;
		$err =~ s/\s+$//;
		$record->{'error'} = $err;
	}
	$record->{'model_ms'} = $model_ms;
	# What the child wrote is the parent's business too: the commit that follows
	# stages this set, and a write made by a subagent used to vanish from it.
	$record->{'touched'} = [ sort keys %touched ];
	unless (defined $record->{'final'} && length $record->{'final'}) {
		my $last = @{$record->{'steps'}} ? $record->{'steps'}[-1]{'observation'} : '';
		$record->{'final'} = length $last ? $last : 'stopped after ' . scalar(@{$record->{'steps'}}) . ' steps';
	}
	$record->{'ms'} = int((Time::HiRes::time() - $child_t0) * 1000);
	return $record;
}

# The tasks one `agent` action asks for, in order. A single `task` is the same
# thing as a `tasks` list of one, so the model may use whichever reads better.
sub coding_action_tasks {
	my ($action) = @_;
	$action = {} unless ref $action eq 'HASH';
	my @tasks;
	if (ref $action->{'tasks'} eq 'ARRAY') {
		foreach my $t ( @{$action->{'tasks'}} ) {
			next unless ref $t eq 'HASH';
			push @tasks, $t;
		}
		return @tasks if @tasks;
	}
	if (defined $action->{'task'} && length "$action->{'task'}") {
		push @tasks, {
			task  => $action->{'task'},
			scope => $action->{'scope'},
			paths => $action->{'paths'},
		};
	}
	return @tasks;
}

# A child may nest one subagent while it is below $coding_child_depth, and
# never beyond it. Returns the refusal reason, or '' when the nested task may
# run: a read-scope parent may not start a write-scope child, and a write-scope
# child's paths must sit inside the parent's allowed paths (a nested child never
# widens its parent's write scope).
sub coding_child_spawn_ok {
	my ($depth, $parent_scope, $parent_paths, $task) = @_;
	$depth = defined $depth && "$depth" =~ /^\d+$/ ? $depth + 0 : 0;
	$parent_scope = lc(defined $parent_scope ? "$parent_scope" : 'read');
	$parent_scope = 'read' unless $parent_scope eq 'write';
	$parent_paths = [] unless ref $parent_paths eq 'ARRAY';
	$task = {} unless ref $task eq 'HASH';
	return 'a subagent at the deepest level (' . $coding_child_depth . ') may not start another subagent'
		if $depth >= $coding_child_depth;
	my $scope = lc($task->{'scope'} // 'read');
	$scope = 'read' unless $scope eq 'write';
	if ($scope eq 'write') {
		return 'a read-scope subagent may not start a write-scope subagent' unless $parent_scope eq 'write';
		my @paths = ref $task->{'paths'} eq 'ARRAY' ? grep { defined $_ && length "$_" } @{ $task->{'paths'} } : ();
		return 'a nested write-scope subagent needs its own paths list' unless @paths;
		my $parent_rooted = grep { &coding_child_norm_path($_) eq '.' } @{$parent_paths};
		return '' if $parent_rooted;
		foreach my $p (@paths) {
			my $np = &coding_child_norm_path($p);
			my $inside = 0;
			foreach my $a (@{$parent_paths}) {
				my $na = &coding_child_norm_path($a);
				next unless length $na && length $np;
				$inside = 1 if $np eq $na || index($np, "$na/") == 0;
			}
			return "nested write path $p is outside this subagent's allowed paths" unless $inside;
		}
	}
	return '';
}

# A child (depth 0 is the run's own agent) may start another child while it is
# below $coding_child_depth; the tree's remaining spawns ($tree_left) are shared
# by every nested child so a loop cannot multiply model spend without bound.
sub coding_child_agent {
	my ($act, $opt, $depth, $tree_left, $touched, $model_ms) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	$depth = defined $depth ? $depth + 0 : 0;
	$tree_left = defined $tree_left ? $tree_left + 0 : $coding_child_tree_max;
	my $parent_scope = lc($opt->{'action'} && ref $opt->{'action'} eq 'HASH' ? ($opt->{'action'}{'scope'} // 'read') : 'read');
	my $parent_paths = $opt->{'action'} && ref $opt->{'action'} eq 'HASH' && ref $opt->{'action'}{'paths'} eq 'ARRAY'
		? $opt->{'action'}{'paths'} : [];
	my @asked = &coding_action_tasks($act);
	return 'no task to run' unless @asked;
	my @tasks;
	my @refusals;
	foreach my $t (@asked) {
		my $why = &coding_child_spawn_ok($depth, $parent_scope, $parent_paths, $t);
		if (length $why) { push @refusals, 'refused: ' . (defined $t->{'task'} && length "$t->{'task'}" ? substr("$t->{'task'}", 0, 60) . ': ' : '') . $why; next; }
		push @tasks, $t;
	}
	return join("\n", @refusals) unless @tasks;
	return "refused: the nested subagent budget is spent" if $tree_left <= 0;
	my $extra = 0;
	if (scalar @tasks > $tree_left) {
		$extra = scalar(@tasks) - $tree_left;
		@tasks = @tasks[ 0 .. ($tree_left - 1) ];
	}
	my $clash = &coding_child_batch_clash(\@tasks);
	return $clash if length $clash;
	my $left = $tree_left - scalar(@tasks);
	my $share = $left > 0 ? int($left / scalar(@tasks)) : 0;
	my $child_opt = {
		model        => $opt->{'model'},
		fallback     => $opt->{'fallback'},
		thinking     => $opt->{'thinking'},
		parent_task  => ($opt->{'action'} && ref $opt->{'action'} eq 'HASH' ? ($opt->{'action'}{'task'} // '') : ''),
		depth        => $depth + 1,
		tree_left    => $share,
		count        => 0,
		run          => $opt->{'run'},
		privacy_scope => $opt->{'privacy_scope'},
		conversation => $opt->{'conversation'},
		phase        => $opt->{'phase'},
		system       => $opt->{'system'},
		parent_pid   => $opt->{'parent_pid'},
	};
	my $batch = &coding_run_subagents(\@tasks, $child_opt);
	foreach my $r (@{ $batch->{'records'} }) {
		if (ref $touched eq 'HASH') {
			foreach my $f ( ref $r->{'touched'} eq 'ARRAY' ? @{ $r->{'touched'} } : () ) { $touched->{$f} = 1; }
		}
		if (ref $model_ms eq 'SCALAR') { $$model_ms += ($r->{'model_ms'} // 0); }
	}
	my @lines = map { &coding_child_line($_) } @{ $batch->{'records'} };
	push @lines, "$extra more tasks were not attempted (nested subagent budget spent)" if $extra;
	push @lines, @refusals if @refusals;
	return join("\n", @lines);
}

# The record a task that never ran still gets, so the parent has one answer per
# task and the person can see which one was refused and why.
sub coding_child_refused {
	my ($action, $why) = @_;
	$action = {} unless ref $action eq 'HASH';
	my $scope = lc($action->{'scope'} // 'read');
	$scope = 'read' unless $scope eq 'write';
	return {
		task    => ($action->{'task'} // ''),
		scope   => $scope,
		paths   => (ref $action->{'paths'} eq 'ARRAY' ? [ @{$action->{'paths'}} ] : []),
		steps   => [],
		touched => [],
		error   => (defined $why && length $why ? "$why" : 'the subagent could not run'),
	};
}

# Two write-scope subagents running at the same time must not share a path: the
# second write would replace the first and neither would say so. Read-only
# children may overlap freely. Returns the reason a batch is refused, or ''.
sub coding_child_batch_clash {
	my ($tasks) = @_;
	$tasks = [] unless ref $tasks eq 'ARRAY';
	return '' if scalar @{$tasks} < 2;
	my @writes;
	foreach my $i ( 0 .. $#{$tasks} ) {
		my $t = $tasks->[$i];
		next unless ref $t eq 'HASH' && lc($t->{'scope'} // 'read') eq 'write';
		next unless ref $t->{'paths'} eq 'ARRAY';
		push @writes, [ $i + 1, $t ];
	}
	my $repo = &subs::coding_repo();
	my $repo_ok = defined $repo && length $repo ? 1 : 0;
	for my $a ( 0 .. $#writes ) {
		for my $b ( $a + 1 .. $#writes ) {
			my ($na, $ta) = @{ $writes[$a] };
			my ($nb, $tb) = @{ $writes[$b] };
			foreach my $x ( @{ $ta->{'paths'} } ) {
				foreach my $y ( @{ $tb->{'paths'} } ) {
					my $px = &coding_child_norm_path($x);
					my $py = &coding_child_norm_path($y);
					next unless length $px && length $py;
					# judge the folder each scope really names: two names for one
					# folder (a symlink, a different spelling) clash just the same
					if ($repo_ok) {
						my $rx = &coding_real_path("$repo/$px");
						my $ry = &coding_real_path("$repo/$py");
						$px = $rx if length $rx;
						$py = $ry if length $ry;
					}
					my $clash = ($px eq '.' || $py eq '.'
						|| $px eq $py
						|| index($px, "$py/") == 0
						|| index($py, "$px/") == 0) ? 1 : 0;
					next unless $clash;
					return "tasks $na and $nb may both write under $px and $py; send them one at a time";
				}
			}
		}
	}
	return '';
}

# One child's record, off the file it wrote. A missing or unreadable file is a
# refusal record, never a hole in the list the parent is handed.
sub coding_child_record_read {
	my ($scratch, $slot, $task, $stopped) = @_;
	my $json = '';
	if (open(my $fh, '<', "$scratch/$slot.json")) {
		local $/;
		$json = <$fh>;
		close $fh;
	}
	my $record = length $json ? eval { decode_json($json) } : undef;
	return $record if ref $record eq 'HASH';
	return &coding_child_refused($task, length $stopped
		? "the run was $stopped before this subagent finished"
		: 'the subagent ended without a record');
}

# Run a batch of subagent tasks at the same time, one forked child each, and
# return { records => [...], stopped => '' } - the records in the order the tasks
# were asked for, and why the batch stopped short when it did. A child re-dials
# its own database connection (database_grabber detaches an inherited handle on
# a pid change), writes its record to a file of its own, and leaves with
# POSIX::_exit so it never runs the parent's destructors. One task is the plain
# path: no fork, no files.
sub coding_run_subagents {
	my ($tasks, $opt) = @_;
	$tasks = [] unless ref $tasks eq 'ARRAY';
	$opt = {} unless ref $opt eq 'HASH';
	my @records;
	my $out = { records => \@records, stopped => '' };
	return $out unless @{$tasks};
	if (scalar @{$tasks} == 1) {
		my %child_opt = (
			%{$opt},
			action => $tasks->[0],
			slot   => 0,
			count  => ($opt->{'count'} // 0),
		);
		# One task is the plain path, but it shows the same live child the forked
		# batch does: the parent's current.children[0] is written by callbacks,
		# never by a child of its own.
		my $state = $opt->{'state'};
		if (ref $state eq 'HASH') {
			my $action = ref $tasks->[0] eq 'HASH' ? $tasks->[0] : {};
			$state->{'current'} = {
				state    => 'subagents',
				total    => 1,
				done     => 0,
				children => [ {
					slot      => 0,
					task      => substr(($action->{'task'} // ''), 0, 120),
					name      => &coding_child_name(($action->{'task'} // ''), 0),
					model     => ($opt->{'model'} // ''),
					started   => &subs::rightNow(),
					state     => 'thinking',
					reasoning => '',
					steps     => [],
				} ],
				at => &subs::rightNow(),
			};
			my $live = &coding_child_live_saver($state, $opt);
			$live->();
			$child_opt{'on_delta'} = sub {
				my ($kind, $piece) = @_;
				return unless defined $piece && length $piece;
				my $kid = $state->{'current'}{'children'}[0];
				return unless ref $kid eq 'HASH';
				$kid->{'state'} = 'thinking';
				if (($kind // 'text') eq 'reasoning') {
					$kid->{'reasoning'} = &coding_child_cap_head($piece);
				}
				$live->();
			};
			$child_opt{'on_step'} = sub {
				my ($step) = @_;
				my $kid = $state->{'current'}{'children'}[0];
				return unless ref $kid eq 'HASH';
				my $line = &coding_child_step_line($step);
				if (length $line) {
					$kid->{'state'} = 'acting';
					push @{ $kid->{'steps'} }, $line;
					splice(@{ $kid->{'steps'} }, 0, scalar(@{ $kid->{'steps'} }) - $coding_child_steps_max)
						if scalar(@{ $kid->{'steps'} }) > $coding_child_steps_max;
				}
				$live->();
			};
		}
		$records[0] = &coding_run_subagent(\%child_opt);
		# A single child converges the same way a batch does: its finished
		# summary replaces the live entry, and the parent's done count moves.
		if (ref $opt->{'on_child'} eq 'CODE') {
			eval { $opt->{'on_child'}->($records[0], 0) };
		}
		return $out;
	}
	my $scratch = File::Temp::tempdir(CLEANUP => 1);
	my @pids;
	my $fork_failed = 0;
	foreach my $slot ( 0 .. $#{$tasks} ) {
		my $action = $tasks->[$slot];
		my $pid = fork();
		unless (defined $pid) { $fork_failed = 1; last; }
		if (!$pid) {
			# Its own process group, so a stop reaches the commands the child
			# itself runs, not just the perl process.
			eval { setpgrp(0, 0) };
			# This child's own append-only stream. It opens, appends and flushes
			# each event here; the parent reads it and never the other way round.
			my $event_path = "$scratch/$slot.events";
			my $event_bytes = -f $event_path ? (-s $event_path) : 0;
			$event_bytes = 0 unless defined $event_bytes;
			my ($event_fh, $event_closed);
			my $task_text = ref $action eq 'HASH' ? ($action->{'task'} // '') : '';
			my $emit = sub {
				my ($kind, $fields) = @_;
				return if $event_closed || $event_bytes >= $coding_child_event_file_bytes;
				$fields = {} unless ref $fields eq 'HASH';
				my $ev = {
					at    => &subs::rightNow(),
					kind  => ($kind // ''),
					slot  => $slot,
					task  => substr("$task_text", 0, 120),
					name  => &coding_child_name($task_text, $slot),
					model => ($opt->{'model'} // ''),
					%$fields,
				};
				my $line = eval { encode_json($ev) };
				return unless defined $line;
				$line .= "\n";
				unless ($event_fh) {
					unless (open($event_fh, '>>', $event_path)) { $event_closed = 1; return }
					$event_fh->autoflush(1);
				}
				print $event_fh $line;
				$event_bytes += length $line;
			};
			my $on_delta = sub {
				my ($kind, $piece) = @_;
				return unless defined $piece && length $piece;
				if (($kind // 'text') eq 'reasoning') {
					$emit->('thinking', { reasoning => &coding_child_cap_head($piece) });
				}
				else {
					$emit->('thinking', { text => &coding_child_cap_tail($piece) });
				}
			};
			my $on_step = sub {
				my ($step) = @_;
				$emit->('acting', { step => &coding_child_step_line($step) });
			};
			my $record;
			my $ok = eval {
				$record = &coding_run_subagent({
					%{$opt},
					action     => $action,
					slot       => $slot,
					count      => ($opt->{'count'} // 0) + $slot,
					parent_pid => $$,
					on_delta   => $on_delta,
					on_step    => $on_step,
				});
				1;
			};
			if (!$ok || ref $record ne 'HASH') {
				my $why = $@ || 'the subagent process ended without a record';
				$why =~ s/\s+$//;
				$record = &coding_child_refused($action, $why);
			}
			my $failed = (($record->{'error'} // '') ne '') ? 1 : 0;
			my $said = $failed ? 'failed: ' . $record->{'error'}
				: (length($record->{'final'} // '') ? $record->{'final'} : 'done');
			$emit->('done', { said => &coding_child_cap_head($said), ok => $failed ? 0 : 1, ms => ($record->{'ms'} // 0) });
			my $json = eval { encode_json($record) };
			if (!defined $json) {
				# Keep the reason, even when the record itself will not encode.
				$json = eval { encode_json(&coding_child_refused($action, 'the subagent record could not be written')) };
			}
			if (defined $json && open(my $fh, '>', "$scratch/$slot.json")) {
				print $fh $json;
				close $fh;
			}
			POSIX::_exit(0);
		}
		$pids[$slot] = $pid;
	}
	if ($fork_failed) {
		# A batch that cannot start whole starts not at all, and charges nothing.
		my @started = grep { defined } @pids;
		foreach my $pid ( @started ) { kill 'TERM', -$pid; kill 'TERM', $pid; }
		foreach my $pid ( @started ) { waitpid($pid, 0); }
		my $why = 'could not start every subagent in the batch';
		$out->{'records'} = [ map { &coding_child_refused($_, $why) } @{$tasks} ];
		return $out;
	}
	my %alive = map { defined $_ ? ($_ => 1) : () } @pids;
	my %slot_of = map { defined $pids[$_] ? ($pids[$_] => $_) : () } 0 .. $#pids;
	my %stopped_slot;
	my $stopped = '';
	my $master = $ENV{JAWNOS_MASTER_PID} || 0;
	# The live view the parent folds its children's events into. The first look is
	# one interval out, so a child that finishes at once is reported by its
	# record, not by a half-drawn row.
	my $state = $opt->{'state'};
	my @slot_tasks = map { ref $_ eq 'HASH' ? ($_->{'task'} // '') : '' } @{$tasks};
	my %event_pos;
	my $last_merge = &subs::rightNow();
	my $last_save = $last_merge;
	my $dirty = 0;
	while (%alive) {
		foreach my $pid ( keys %alive ) {
			my $done = waitpid($pid, POSIX::WNOHANG);
			# -1 with ECHILD means it was already reaped; -1 on EINTR does not.
			next unless $done == $pid || ($done == -1 && $!{ECHILD});
			delete $alive{$pid};
			my $slot = $slot_of{$pid};
			next unless defined $slot && !defined $records[$slot];
			# A finished child has written its record; read it now, so the panel
			# can count it while the others are still working.
			if ($stopped_slot{$slot}) {
				my $rec = &coding_child_refused($tasks->[$slot], 'stopped at your request');
				$rec->{'stopped'} = 1;
				$rec->{'final'} = 'Stopped at your request.';
				$rec->{'name'} = &coding_child_name(($tasks->[$slot]{'task'} // ''), $slot);
				$rec->{'model'} = ($opt->{'model'} // '');
				$records[$slot] = $rec;
			}
			else {
				$records[$slot] = &coding_child_record_read($scratch, $slot, $tasks->[$slot], '');
			}
			if (ref $opt->{'on_child'} eq 'CODE') {
				eval { $opt->{'on_child'}->($records[$slot], $slot) };
			}
		}
		last unless %alive;
		# A run stopped at the person's request, or a house whose master is
		# gone, must not keep several model calls going.
		my $fresh = $opt->{'run'} ? &coding_run_state_load($opt->{'run'}) : {};
		if (ref $fresh eq 'HASH' && $fresh->{'cancel'}) { $stopped = 'cancelled'; last; }
		if ($master && !kill(0, $master)) { $stopped = 'orphaned'; last; }
		# A single child's Stop asks just that fork to end; the others keep
		# working. Its process group goes with it so a command does not outlive
		# the press.
		foreach my $pid ( keys %alive ) {
			my $slot = $slot_of{$pid};
			next unless defined $slot && !$stopped_slot{$slot};
			if (&coding_child_cancel_requested($opt->{'run'}, $slot)) {
				$stopped_slot{$slot} = 1;
				kill 'TERM', -$pid; kill 'TERM', $pid;
			}
		}
		# Merge each child's new events into the parent's snapshot about twice a
		# second, and save at most about once a second. Only this parent reads
		# those files; a child never writes `coding_run_<id>`.
		if (ref $state eq 'HASH' && ($state->{'current'}{'state'} // '') eq 'subagents') {
			my $now = &subs::rightNow();
			if (($now - $last_merge) >= 500) {
				$last_merge = $now;
				$dirty = 1 if &coding_child_events_merge($state, scalar(@{$tasks}), $scratch, \%event_pos, \@slot_tasks);
			}
			if ($dirty && ($now - $last_save) >= 700) {
				$last_save = $now;
				$dirty = 0;
				$state->{'updated'} = $now;
				&coding_run_state_save($opt->{'run'}, $state) if defined $opt->{'run'};
				&coding_run_push($opt->{'run'}, $opt->{'conversation'}, $state);
			}
		}
		select(undef, undef, undef, 0.25);
	}
	if (length $stopped) {
		foreach my $pid ( keys %alive ) { kill 'TERM', -$pid; kill 'TERM', $pid; }
		# A child that will not take the message must not hold the one worker
		# slot forever.
		my %left = %alive;
		my $give_up = time + 5;
		while (%left && time <= $give_up) {
			foreach my $pid ( keys %left ) {
				my $done = waitpid($pid, POSIX::WNOHANG);
				delete $left{$pid} if $done == $pid || ($done == -1 && $!{ECHILD});
			}
			last unless %left;
			select(undef, undef, undef, 0.1);
		}
		foreach my $pid ( keys %left ) { kill 'KILL', $pid; waitpid($pid, 0); }
	}
	foreach my $slot ( 0 .. $#{$tasks} ) {
		next if defined $records[$slot];
		$records[$slot] = &coding_child_record_read($scratch, $slot, $tasks->[$slot], $stopped);
	}
	$out->{'stopped'} = $stopped;
	return $out;
}

# One line the parent's transcript can carry for a child: its last word, or why
# it failed.
sub coding_child_line {
	my ($record) = @_;
	$record = {} unless ref $record eq 'HASH';
	my $line = (($record->{'error'} // '') ne '')
		? 'subagent failed: ' . $record->{'error'}
		: 'subagent: ' . (length($record->{'final'} // '') ? $record->{'final'} : 'done');
	$line = substr($line, 0, 2000) . '…' if length($line) > 2000;
	return $line;
}

# The head of a child's reasoning and the tail of its answer: the start of a
# thought is where it began, the end of an answer is where it arrived. Both are
# capped hard, so a batch of ten children cannot make a run snapshot large.
sub coding_child_cap_head {
	my ($text, $max) = @_;
	return '' unless defined $text;
	$text = "$text";
	$max = $coding_child_event_bytes unless defined $max;
	return $text if length($text) <= $max;
	return substr($text, 0, $max) . '…';
}

sub coding_child_cap_tail {
	my ($text, $max) = @_;
	return '' unless defined $text;
	$text = "$text";
	$max = $coding_child_event_bytes unless defined $max;
	return $text if length($text) <= $max;
	return '…' . substr($text, -$max);
}

# One child action as the single line the parent's live tree shows: the verb and
# what it acted on, never the observation, so a row stays a row.
sub coding_child_step_line {
	my ($step) = @_;
	$step = {} unless ref $step eq 'HASH';
	my $act = ref $step->{'action'} eq 'HASH' ? $step->{'action'} : {};
	my $verb = defined $act->{'action'} ? "$act->{'action'}" : '';
	my $what = '';
	if ($verb eq 'run') { $what = defined $act->{'command'} ? "$act->{'command'}" : '' }
	elsif (defined $act->{'path'}) { $what = "$act->{'path'}" }
	elsif (defined $act->{'dir'}) { $what = "$act->{'dir'}" }
	my $line = length $what ? "$verb $what" : $verb;
	$line =~ s/\x00//g;
	$line =~ s/\s+/ /g;
	$line =~ s/^\s+|\s+$//g;
	$line = substr($line, 0, 160) . '…' if length($line) > 160;
	return $line;
}

# Fold the new lines of every child's append-only event file into the run's
# `current` children. Only the parent calls this: a child writes its own file and
# never the parent's snapshot. `$positions` remembers how far each file was read
# and `$tasks` names the slot a file belongs to. Returns how many events were
# read, so the caller can throttle its own save.
sub coding_child_events_merge {
	my ($state, $total, $scratch, $positions, $tasks) = @_;
	return 0 unless ref $state eq 'HASH' && defined $scratch && length $scratch;
	$positions = {} unless ref $positions eq 'HASH';
	$tasks = [] unless ref $tasks eq 'ARRAY';
	my $cur = ref $state->{'current'} eq 'HASH' ? $state->{'current'} : {};
	return 0 unless ($cur->{'state'} // '') eq 'subagents';
	my %kids;
	foreach my $k ( ref $cur->{'children'} eq 'ARRAY' ? @{ $cur->{'children'} } : () ) {
		next unless ref $k eq 'HASH' && defined $k->{'slot'};
		$kids{ $k->{'slot'} } = $k;
	}
	my $read = 0;
	foreach my $slot ( 0 .. $#{$tasks} ) {
		my $path = "$scratch/$slot.events";
		next unless -f $path;
		my $pos = $positions->{$slot} // 0;
		my $size = -s $path;
		$size = 0 unless defined $size;
		$pos = 0 if $pos > $size;
		next if $size <= $pos;
		open(my $fh, '<', $path) or next;
		binmode($fh);
		seek($fh, $pos, 0) if $pos;
		my $consumed = $pos;
		while (my $line = <$fh>) {
			# A write caught mid-line is not an event yet: leave it for next time.
			last unless $line =~ /\n\z/;
			$consumed += length $line;
			my $ev = eval { decode_json($line) };
			next unless ref $ev eq 'HASH';
			$read++;
			my $kid = $kids{$slot} // {
				slot      => $slot,
				task      => substr(defined $tasks->[$slot] ? "$tasks->[$slot]" : '', 0, 120),
				name      => &coding_child_name((defined $tasks->[$slot] ? "$tasks->[$slot]" : ''), $slot),
				model     => ($ev->{'model'} // ''),
				started   => ($ev->{'at'} // &subs::rightNow()),
				state     => 'thinking',
				reasoning => '',
				steps     => [],
			};
			my $kind = $ev->{'kind'} // '';
			if ($kind eq 'thinking') {
				$kid->{'state'} = 'thinking';
				if (defined $ev->{'reasoning'} && length $ev->{'reasoning'}) {
					$kid->{'reasoning'} = &coding_child_cap_head($ev->{'reasoning'});
				}
			}
			elsif ($kind eq 'acting') {
				$kid->{'state'} = 'acting';
				my $step = defined $ev->{'step'} ? "$ev->{'step'}" : '';
				if (length $step) {
					push @{ $kid->{'steps'} }, $step;
					splice(@{ $kid->{'steps'} }, 0, scalar(@{ $kid->{'steps'} }) - $coding_child_steps_max)
						if scalar(@{ $kid->{'steps'} }) > $coding_child_steps_max;
				}
			}
			elsif ($kind eq 'done') {
				$kid->{'state'} = 'done';
				$kid->{'said'} = &coding_child_cap_head($ev->{'said'}) if defined $ev->{'said'};
				$kid->{'ok'} = $ev->{'ok'} ? 1 : 0 if defined $ev->{'ok'};
				$kid->{'ms'} = $ev->{'ms'} + 0 if defined $ev->{'ms'};
			}
			$kids{$slot} = $kid;
		}
		close $fh;
		$positions->{$slot} = $consumed;
	}
	return 0 unless $read;
	my @out = map { $kids{$_} } sort { $a <=> $b } keys %kids;
	$state->{'current'} = {
		%$cur,
		state    => 'subagents',
		total    => $total,
		done     => scalar(grep { defined $_->{'ok'} } @out),
		children => [ @out ],
		at       => &subs::rightNow(),
	};
	return $read;
}

# A throttled save+push for a live child update, the same idea as the parent's own
# sink: at most one snapshot every 700 ms, so a chatty child cannot rewrite the
# run once per token. No run id, no save: a direct caller only gets the state.
sub coding_child_live_saver {
	my ($state, $opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $last_save;
	return sub {
		return 0 unless ref $state eq 'HASH' && defined $opt->{'run'};
		my $now = &subs::rightNow();
		return 0 if defined $last_save && ($now - $last_save) < 700;
		$last_save = $now;
		$state->{'updated'} = $now;
		&coding_run_state_save($opt->{'run'}, $state);
		&coding_run_push($opt->{'run'}, $opt->{'conversation'}, $state);
		return 1;
	};
}

# Apply one exact patch to $text. The block is a literal, not a pattern: exact
# match only, unique unless "all" is set, so a small change stays small and a
# miss is reported rather than guessed at. Returns ($new_text, $line, $count) or
# (undef, 0, 0, $why).
# A source file is bytes on disk and characters in the model's context. Decode a
# valid UTF-8 read so a comment's arrow is the arrow, not the two mojibake
# characters; invalid bytes are left as they came. Writes stay byte-safe in
# coding_write_file, so the round trip preserves the file's UTF-8.
sub coding_text_chars {
	my ($text) = @_;
	return '' unless defined $text;
	return $text if utf8::is_utf8($text);
	my $copy = $text;
	return utf8::decode($copy) ? $copy : $text;
}

sub coding_patch_text {
	my ($text, $old, $new, $all) = @_;
	$text = '' unless defined $text;
	$old  = '' unless defined $old;
	$new  = '' unless defined $new;
	return (undef, 0, 0, 'patch needs a non-empty "old" block') unless length $old;
	return (undef, 0, 0, 'patch "old" and "new" are identical') if $old eq $new;
	return (undef, 0, 0, 'refused: a patch block is capped at 200000 bytes')
		if length($old) > 200_000 || length($new) > 200_000;

	my $quoted = quotemeta $old;
	my $count  = () = $text =~ /$quoted/g;
	return (undef, 0, 0, 'no match: the "old" text does not appear in that file') unless $count;
	return (undef, 0, 0, "ambiguous: the \"old\" text appears $count times; include more context or set \"all\"")
		if $count > 1 && !$all;

	my $at  = 1 + ( substr($text, 0, index($text, $old)) =~ tr/\n// );
	my $out = $text;
	if ($all) { $out =~ s/$quoted/$new/g }
	else      { $out =~ s/$quoted/$new/ }
	return ($out, $at, $count);
}

# One range of a file, so an agent that needs a symbol does not pull a
# 1,000-line file into its context. offset is 1-based; limit is capped so a bad
# number cannot silently become a whole-file read.
sub coding_read_range {
	my ($text, $offset, $limit) = @_;
	$text = '' unless defined $text;
	my @lines = split /\n/, $text;
	return '' unless @lines;
	my $from  = (defined $offset && $offset =~ /^\d+$/ && $offset > 0) ? $offset + 0 : 1;
	my $count = (defined $limit  && $limit  =~ /^\d+$/ && $limit  > 0) ? $limit  + 0 : 200;
	$count = 200 if $count > 200;
	return 'no such range' if $from > @lines;
	my $to = $from + $count - 1;
	$to = scalar @lines if $to > @lines;
	return join("\n", @lines[ $from - 1 .. $to - 1 ]);
}

# Write $content to $abs, which coding_path has already resolved and checked. A
# destination that is a symlink is refused rather than followed, and the file is
# written whole (a temp file in the same folder, then a rename) so neither the
# verifier nor a commit can read a half-written file. Returns '' on success, or
# the sentence to hand the agent.
sub coding_write_file {
	my ($abs, $content) = @_;
	return 'could not write that file' unless defined $abs && length $abs;
	$content = '' unless defined $content;
	# A symlink planted where the file goes would take the write with it. The
	# resolved path has no symlink in it, so one can only appear after the check.
	return 'refused: that path is a symlink, which the agent may not write through' if -l $abs;
	require File::Basename;
	my $dir = File::Basename::dirname($abs);
	unless (-d $dir) {
		require File::Path;
		eval { File::Path::make_path($dir) };
		return 'could not make that folder' unless -d $dir;
	}
	my $bytes = $content;
	# The same bytes the old whole-file write produced, without a wide-character
	# warning on the way out.
	utf8::encode($bytes) if utf8::is_utf8($bytes);
	# A rename would otherwise hand an executable script the plain file mode.
	my $mode = -f $abs ? ((stat($abs))[2] & 07777) : undef;
	require Fcntl;
	my $tmp = $abs . '.jawn-tmp-' . $$;
	my $flags = Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL();
	$flags |= Fcntl::O_NOFOLLOW() if defined &Fcntl::O_NOFOLLOW;
	my $fh;
	unless (sysopen($fh, $tmp, $flags, 0666)) {
		return 'could not write that file';
	}
	binmode($fh);
	# sysopen's mode is filtered by the umask; an existing file keeps its own.
	chmod($mode, $tmp) if defined $mode;
	my $ok = print $fh $bytes;
	$ok = 0 unless close($fh);
	unless ($ok) {
		unlink $tmp;
		return 'could not write that file';
	}
	# rename replaces the destination entry; it does not follow a symlink there.
	unless (rename($tmp, $abs)) {
		unlink $tmp;
		return 'could not write that file';
	}
	return '';
}

# A path as one shell word. The review and the commit both build a command line
# from filenames the agent chose, and a name may hold a space - or a `$`, which
# a double-quoted word would expand.
sub coding_shell_quote {
	my $s = defined $_[0] ? "$_[0]" : '';
	$s =~ s/'/'\\''/g;
	return "'" . $s . "'";
}

# The paths a commit stages: what the run wrote, plus VERSION, which the commit
# always includes. The review and the commit read this one list, so what a person
# approves is what the commit stages - VERSION used to be committed unreviewed.
sub coding_review_files {
	my ($touched) = @_;
	my %seen;
	my @files;
	foreach my $f ( ref $touched eq 'HASH' ? sort keys %{$touched} : () ) {
		next unless defined $f && length "$f";
		next if $seen{"$f"}++;
		push @files, "$f";
	}
	my $repo = &subs::coding_repo();
	if (defined $repo && length $repo && -f "$repo/VERSION" && !$seen{'VERSION'}++) {
		push @files, 'VERSION';
	}
	return @files;
}

# The diff a commit would ship, for the person reviewing it, and a fingerprint of
# it. A new file is invisible to `git diff` until it is in an index, so `add -N`
# marks it intent-to-add in a throwaway index seeded from HEAD: the real index is
# never touched, because an intent-to-add left behind by a refused review changes
# what the person's next commit does.
#
# The review fails closed. A path this cannot put on a command line, or a git
# call that fails, is an error - never an empty diff that a caller would read as
# "nothing to review" and auto-approve.
our $coding_diff_view_bytes = 20000;

sub coding_diff_bundle {
	my ($files) = @_;
	my $out = { text => '', hash => '', truncated => 0, error => '' };
	return $out unless ref $files eq 'ARRAY' && scalar @{$files};
	my $repo = &subs::coding_repo();
	unless (defined $repo && length $repo) {
		$out->{'error'} = 'the repository is not set, so the change cannot be shown';
		return $out;
	}
	my @safe;
	foreach my $path ( @{$files} ) {
		my $raw = defined $path ? "$path" : '';
		my $rel = $raw;
		$rel =~ s{^\./+}{};
		$rel =~ s{^/+}{};
		$rel =~ s{/+$}{};
		next unless length $rel;
		# Refused, not rewritten: a rewritten name matches no file (a `+` becomes
		# nothing, a non-ASCII letter loses its bytes) and the empty diff that
		# follows would read as an approval of a change nobody saw.
		if ($rel =~ m{(^|/)\.\.(/|$)} || $rel !~ m{^[A-Za-z0-9_.][A-Za-z0-9_./-]*$}) {
			$out->{'error'} = 'cannot show a diff for that path: ' . $raw;
			return $out;
		}
		push @safe, $rel;
	}
	unless (@safe) {
		$out->{'error'} = 'there is nothing to review';
		return $out;
	}
	my $scratch = File::Temp::tempdir(CLEANUP => 1);
	my $index = "$scratch/index";
	my $list = join(' ', map { &coding_shell_quote($_) } @safe);
	my $git = 'GIT_INDEX_FILE=' . &coding_shell_quote($index);
	my $cd = 'cd ' . &coding_shell_quote($repo);
	my $trim = sub {
		my $t = defined $_[0] ? "$_[0]" : '';
		$t =~ s/\s+/ /g;
		$t =~ s/^\s+|\s+$//g;
		return substr($t, 0, 300);
	};
	my $setup = `$cd && $git git read-tree HEAD 2>&1`;
	if ($? >> 8) { $out->{'error'} = 'could not read the repository state: ' . $trim->($setup); return $out; }
	my $added = `$cd && $git git add -N -- $list 2>&1`;
	if ($? >> 8) { $out->{'error'} = 'could not prepare the change for review: ' . $trim->($added); return $out; }
	my $text = `$cd && $git git diff --no-color -- $list 2>&1`;
	if ($? >> 8) { $out->{'error'} = 'could not read the diff: ' . $trim->($text); return $out; }
	$text = '' unless defined $text;
	$text =~ s/\x00//g;
	my $full = $text;
	if (length $text > $coding_diff_view_bytes) {
		my $cut = substr($text, 0, $coding_diff_view_bytes);
		# Never end on half a character: the text is encoded into the run state,
		# and half a UTF-8 sequence is not something JSON can carry.
		for (1 .. 3) {
			my $probe = $cut;
			last if utf8::decode($probe);
			chop $cut;
		}
		$text = $cut . "\n... the rest of the diff is not shown\n";
		$out->{'truncated'} = 1;
	}
	$out->{'text'} = $text;
	$out->{'hash'} = Digest::SHA::sha256_hex(join("\n", @safe) . "\x00" . $full);
	return $out;
}

# The diff text alone, for a caller that only wants to show it. An error is an
# empty string here; the gate uses coding_diff_bundle so it can tell the two
# apart and refuse.
sub coding_diff_text {
	my ($files) = @_;
	my $bundle = &coding_diff_bundle($files);
	return $bundle->{'text'};
}

# The answer to a paused commit lives in its own setting, not in the run
# snapshot. The worker owns that snapshot and rewrites it every step and on a
# timeout; a route that read-modify-wrote the same blob could lose either
# write, resurrecting a review no worker will ever consume.
sub coding_verdict_set {
	my ($id, $verdict) = @_;
	return 0 unless defined $id && $id =~ /^[0-9]+$/;
	$verdict = defined $verdict ? "$verdict" : '';
	$verdict = '' unless $verdict eq 'approve' || $verdict eq 'reject';
	&subs::setting_setter({ app => '__president', setting => 'coding_verdict_' . $id, value => $verdict });
	return 1;
}

# Read the verdict and clear it in one step, so one answer is consumed once and
# a stale verdict from an earlier pause cannot answer the next one.
sub coding_verdict_take {
	my ($id) = @_;
	return '' unless defined $id && $id =~ /^[0-9]+$/;
	my $v = &subs::setting_grabber({ app => '__president', setting => 'coding_verdict_' . $id });
	$v = defined $v ? "$v" : '';
	return '' unless $v eq 'approve' || $v eq 'reject';
	&subs::setting_setter({ app => '__president', setting => 'coding_verdict_' . $id, value => '' });
	return $v;
}

# How often a paused run looks for the person's verdict, and how long it waits
# before giving up. The deadline may be handed in for a test, as an absolute ms
# timestamp.
our $coding_approve_poll = 2;
our $coding_approve_timeout = 30 * 60;

# Drop the review offer and put the run back to working.
sub coding_await_resume {
	my ($id, $conversation) = @_;
	my $state = &coding_run_state_load($id);
	$state = {} unless ref $state eq 'HASH';
	delete $state->{'pending_commit'};
	delete $state->{'pending_terminal'};
	$state->{'state'} = 'active';
	$state->{'current'} = { state => 'active', at => &subs::rightNow() };
	$state->{'updated'} = &subs::rightNow();
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $conversation, $state);
	return 1;
}

# The review could not happen (or the tree moved under it): say why and leave the
# offer off the panel. Nothing is committed.
sub coding_await_fail {
	my ($id, $conversation, $why) = @_;
	my $state = &coding_run_state_load($id);
	$state = {} unless ref $state eq 'HASH';
	delete $state->{'pending_commit'};
	$state->{'state'} = 'active';
	$state->{'error'} = defined $why && length $why ? "$why" : 'the change could not be shown for review';
	$state->{'current'} = { state => 'active', at => &subs::rightNow() };
	$state->{'updated'} = &subs::rightNow();
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $conversation, $state);
	return 1;
}

# Pause before a commit and wait for approve/reject/cancel. Returns one word:
# `approved` (run the commit), `rejected`, `cancelled`, `timeout`, `orphaned`,
# `diff_failed` (nothing could be shown) or `changed` (the tree moved after it
# was shown). Only the first of those lets the commit run; every other answer
# stops short, so an unshowable change is never quietly committed.
sub coding_await_commit {
	my ($id, $conversation, $files, $deadline, $ping) = @_;
	$files = [] unless ref $files eq 'ARRAY';
	# Nothing was written. There is no change to show, and the commit itself says
	# so; this is not a review that was skipped.
	return 'approved' unless scalar @{$files};
	my $bundle = &coding_diff_bundle($files);
	if (length $bundle->{'error'}) {
		&coding_await_fail($id, $conversation, $bundle->{'error'});
		return 'diff_failed';
	}
	unless (length $bundle->{'text'}) {
		&coding_await_fail($id, $conversation, 'there is no change to show for this commit');
		return 'diff_failed';
	}
	my $hash = $bundle->{'hash'};
	# A verdict left from an earlier pause must not answer this one.
	&coding_verdict_set($id, '');
	my $now = &subs::rightNow();
	$deadline = $now + $coding_approve_timeout * 1000 unless defined $deadline;
	my $state = &coding_run_state_load($id);
	$state = {} unless ref $state eq 'HASH';
	$state->{'state'} = 'awaiting_approval';
	$state->{'pending_commit'} = {
		files     => [ @{$files} ],
		diff      => $bundle->{'text'},
		hash      => $hash,
		truncated => $bundle->{'truncated'} ? 1 : 0,
		at        => $now,
	};
	$state->{'current'} = { state => 'awaiting_approval', at => $now };
	$state->{'updated'} = $now;
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $conversation, $state);
	my $master = $ENV{JAWNOS_MASTER_PID} || 0;
	while (1) {
		select(undef, undef, undef, $coding_approve_poll);
		if ($master && !kill(0, $master)) { return 'orphaned'; }
		my $verdict = &coding_verdict_take($id);
		if ($verdict eq 'approve') {
			# The commit stages the tree as it is now, so the tree as it is now
			# must still be the change the person was shown.
			my $again = &coding_diff_bundle($files);
			if (length $again->{'error'} || $again->{'hash'} ne $hash) {
				&coding_await_fail($id, $conversation, 'the change moved after it was shown, so nothing was committed');
				return 'changed';
			}
			&coding_await_resume($id, $conversation);
			return 'approved';
		}
		if ($verdict eq 'reject') {
			&coding_await_resume($id, $conversation);
			return 'rejected';
		}
		# The cancel flag still lives in the snapshot; read it, never rewrite it.
		my $fresh = &coding_run_state_load($id);
		if (ref $fresh eq 'HASH' && $fresh->{'cancel'}) {
			return 'cancelled';
		}
		if (&subs::rightNow() > $deadline) {
			return 'timeout';
		}
		if (ref $ping eq 'CODE') { eval { $ping->('waiting for review') }; }
	}
}

# Pause before a terminal command that could destroy something and wait for
# approve/reject/cancel. Returns `approved` (run it), `rejected`, `cancelled`,
# `timeout` or `orphaned`; only the first lets the command run. The proposal is
# the exact command (masked where it carries a secret) and the reason, so the
# person answers the thing they were shown.
sub coding_await_terminal {
	my ($id, $conversation, $action, $why, $deadline, $ping) = @_;
	$action = {} unless ref $action eq 'HASH';
	my $command = &coding_terminal_redact($action->{'command'} // '');
	my $host = ($action->{'host'} // '') =~ /\S/ ? "$action->{'host'}" : 'local';
	&coding_verdict_set($id, '');
	my $now = &subs::rightNow();
	$deadline = $now + $coding_approve_timeout * 1000 unless defined $deadline;
	my $state = &coding_run_state_load($id);
	$state = {} unless ref $state eq 'HASH';
	$state->{'state'} = 'awaiting_approval';
	$state->{'pending_terminal'} = {
		command => $command,
		host    => $host,
		why     => ($why // ''),
		at      => $now,
	};
	$state->{'current'} = { state => 'awaiting_terminal', at => $now };
	$state->{'updated'} = $now;
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $conversation, $state);
	my $master = $ENV{JAWNOS_MASTER_PID} || 0;
	while (1) {
		select(undef, undef, undef, $coding_approve_poll);
		if ($master && !kill(0, $master)) { return 'orphaned'; }
		my $verdict = &coding_verdict_take($id);
		if ($verdict eq 'approve') {
			&coding_await_resume($id, $conversation);
			return 'approved';
		}
		if ($verdict eq 'reject') {
			&coding_await_resume($id, $conversation);
			return 'rejected';
		}
		my $fresh = &coding_run_state_load($id);
		if (ref $fresh eq 'HASH' && $fresh->{'cancel'}) {
			return 'cancelled';
		}
		if (&subs::rightNow() > $deadline) {
			return 'timeout';
		}
		if (ref $ping eq 'CODE') { eval { $ping->('waiting for approval') }; }
	}
}

# Tell an open panel that a run it may be watching just changed. The worker has
# Websocket.pl loaded; a test or a process without the socket must never have a
# save fail because of it, so the send is wrapped.
#
# The frame carries what changed, not only "something changed": the new steps
# (with the index they start at), the live line, the state and the snapshot's
# sequence. A panel that is watching this run draws the frame directly instead
# of waiting for its next poll; the poll stays as a watchdog and for a remote
# host, whose push belongs to the host's websocket, not this gateway's.
# A process that did not send the earlier frames (the web process handling a
# cancel, say) has no sent-count, so its delta is capped to the newest steps;
# the panel asks the poll for anything it is missing.
our %coding_push_steps_sent;
our $coding_push_delta_max = 20;
sub coding_run_push {
	my ($id, $conversation, $state) = @_;
	return 1 unless defined $id && $id =~ /^[0-9]+$/;
	$state = &coding_run_state_load($id) unless ref $state eq 'HASH';
	return 1 unless ref $state eq 'HASH' && scalar keys %{$state};
	my $steps = ref $state->{'steps'} eq 'ARRAY' ? $state->{'steps'} : [];
	my $from = $coding_push_steps_sent{$id} // 0;
	$from = 0 if $from > scalar @{$steps};
	my @tail = $from < scalar @{$steps} ? @{$steps}[ $from .. $#{$steps} ] : ();
	if (@tail > $coding_push_delta_max) {
		@tail = @tail[ -$coding_push_delta_max .. -1 ];
		$from = scalar(@{$steps}) - scalar(@tail);
	}
	$coding_push_steps_sent{$id} = scalar @{$steps};
	my $terminal = ($state->{'state'} // '') eq 'finished' || ($state->{'state'} // '') eq 'failed';
	delete $coding_push_steps_sent{$id} if $terminal;
	# The panel's stats line (elapsed, tokens up/down, tok/s) rides the same
	# frame as the steps, so a push-driven run does not need the poll to keep it
	# current. The ledger read is cached for two seconds: the streaming sink
	# pushes far more often than the spend can move.
	my $spend = &coding_run_spend($id, 2000);
	$conversation = defined $conversation && length $conversation
		? "$conversation" : ($state->{'conversation'} // '');
	my $run_cost = &coding_tokens_cost(($spend->{'tokens_in'} || 0) + ($spend->{'tokens_out'} || 0));
	my $cost = &coding_conversation_cost($conversation);
	# The thread's whole spend, so the bar's Σ total moves on a push, not only
	# on the poll.
	my $conv_spend = &coding_conversation_spend($conversation);
	my $frame = {
		coding_run          => $id + 0,
		coding_conversation => $conversation,
		coding_seq          => ($state->{'seq'} // 0) + 0,
		coding_state        => ($state->{'state'} // ''),
		coding_updated      => ($state->{'updated'} // 0) + 0,
		coding_step_start   => $from + 0,
		coding_steps_len    => scalar @{$steps},
		coding_calls        => $spend->{'calls'},
		coding_tokens_in    => $spend->{'tokens_in'},
		coding_tokens_out   => $spend->{'tokens_out'},
		coding_tokens_cached => ($spend->{'tokens_cached'} // 0) + 0,
		coding_cache_rate   => (($spend->{'tokens_in'} // 0) > 0
			? int(100 * ($spend->{'tokens_cached'} // 0) / $spend->{'tokens_in'} + 0.5) : 0),
		coding_conversation_tokens_in  => ($conv_spend->{'tokens_in'} // 0) + 0,
		coding_conversation_tokens_out => ($conv_spend->{'tokens_out'} // 0) + 0,
		coding_run_cost     => $run_cost->{'cost'} || 0,
		coding_run_cost_currency => ($run_cost->{'cost_currency'} // ''),
		coding_run_cost_text => ($run_cost->{'cost_text'} // ''),
		coding_cost         => $cost->{'cost'} || 0,
		coding_cost_currency => ($cost->{'cost_currency'} // ''),
		coding_cost_text    => ($cost->{'cost_text'} // ''),
		coding_started      => ($state->{'started'} // 0) + 0,
		coding_finished     => ($state->{'finished'} // 0) + 0,
		coding_model_ms     => ($state->{'model_ms'} // 0) + 0,
		coding_semantic_mode => ($state->{'semantic_mode'} // ''),
		coding_tools        => &coding_tool_counts($steps),
		coding_steps        => [ @tail ],
		coding_current      => (ref $state->{'current'} eq 'HASH' ? $state->{'current'} : {}),
		coding_final        => ($state->{'final'} // ''),
		coding_version      => ($state->{'version'} // ''),
		coding_error        => ($state->{'error'} // ''),
		coding_title        => ($state->{'title'} // ''),
		coding_pending_commit => (ref $state->{'pending_commit'} eq 'HASH' ? $state->{'pending_commit'} : {}),
		coding_pending_terminal => (ref $state->{'pending_terminal'} eq 'HASH' ? $state->{'pending_terminal'} : {}),
		coding_access       => ($state->{'access'} // 'sandbox'),
		coding_phase        => ($state->{'phase'} // 'write'),
		coding_stop_reason  => ($state->{'stop_reason'} // ''),
	};
	eval { &Websocket::send('server', $frame); };
	# A gateway watching this run from another machine hears this machine's
	# websocket only through the relay. The final frame goes out before the
	# subscription is dropped.
	eval { &subs::agent_host_relay($id, $frame) };
	eval { &subs::agent_host_relay_forget($id) } if $terminal;
	return 1;
}

# A Pen handoff asked the run from a room, so its answer belongs back in that
# room as well as in the IDE thread: a person who pressed "Send to Coding agent"
# should not have to open another window to learn what it said. The row is a
# plain, public message (Pen's own render seals it on the way out, exactly like
# a sense's) attributed to the Coding agent, and the live frame carries the
# envelope the mail socket already delivers. The uuid is derived from the run,
# so a retried finish updates the one bubble instead of appending a second.
# Best effort: a Pen write must never fail the run.
sub coding_pen_reply {
	my ($id, $state) = @_;
	$state = &coding_run_state_load($id) unless ref $state eq 'HASH';
	return 0 unless ref $state eq 'HASH' && scalar keys %{$state};
	my $uuid = (defined $state->{'pen_uuid'} && !ref $state->{'pen_uuid'}) ? "$state->{'pen_uuid'}" : '';
	# A handoff from before the room id rode the job still names it in the
	# conversation, so an older queued run answers too.
	if (!length $uuid) {
		my $conversation = defined $state->{'conversation'} ? "$state->{'conversation'}" : '';
		# `pen-room` is the client's fallback name when it knows no conversation;
		# there is no room to answer, so it is not one.
		$uuid = $1 if $conversation =~ /\Apen-([A-Za-z0-9_-]{1,80})\z/ && $1 ne 'room';
	}
	$uuid =~ s/[^A-Za-z0-9_-]//g;
	return 0 unless length $uuid;
	my $final = (defined $state->{'final'} && !ref $state->{'final'}) ? "$state->{'final'}" : '';
	my $error = (defined $state->{'error'} && !ref $state->{'error'}) ? "$state->{'error'}" : '';
	# The same words the IDE thread files as the run's answer, so the room and
	# the panel never disagree about what the run said.
	my $text = length $final ? $final
		: (length $error ? 'The run failed: ' . $error : 'The run finished.');
	my $now = &subs::rightNow();
	my $row = {
		uuid => substr(Digest::SHA::sha1_hex('coding-pen-reply:' . $state->{'conversation'} . ':' . $id), 0, 40),
		conversation_uuid => $uuid,
		timestamp => $now,
		server_time => $now,
		manager_file => &subs::manager_file_maker('pen'),
		person => 'coding',
		subject => 'Coding agent',
		status => 'public',
		body => $text,
		contact => 'pen',
	};
	# Upsert: a deterministic uuid means a second finish (a retry, a repaired
	# job) refreshes the bubble rather than doubling it.
	my $existing = eval { &subs::db_select('pen_messages', undef, { uuid => $row->{'uuid'} })->hash } || {};
	if (ref $existing eq 'HASH' && scalar keys %{$existing}) {
		eval { &subs::db_update('pen_messages', { body => $text, status => 'public', server_time => $now }, { uuid => $row->{'uuid'} }) };
	}
	else {
		eval { &subs::db_insert('pen_messages', $row) };
	}
	# Push the finished bubble to the windows watching Pen, the road a sense
	# answer takes. A worker with no live window still filed the row; the next
	# render draws it from the store.
	$row->{'decrypted'} = 'yes';
	my $controller = eval { &subs::c_maker() };
	my $me = eval { &subs::manager_file_maker('') } || '';
	if (ref $controller) {
		my $envelope = eval {
			$controller->render_to_string(
				template => 'mail/message',
				'm' => $row,
				'me' => $me,
			);
		};
		if (defined $envelope && length $envelope) {
			$row->{'envelope'} = $envelope;
			$row->{'type'} = 'message';
			eval { &Websocket::mail_send($row) };
		}
	}
	return 1;
}

# Run one git command with an argument list - never a shell - and hand back its
# merged output and whether it succeeded. The worktree name is sanitised below,
# but the list form means a name can never become a command even if that changes.
# A coderef, like Subtitle's private reader: the domain loader maps every public
# sub and this one is only called from this file.
our $coding_git_run = sub {
	my @args = @_;
	require IPC::Open3;
	require Symbol;
	my $fh = Symbol::gensym();
	my $in;
	my $pid = eval { IPC::Open3::open3($in, $fh, $fh, @args) };
	return ('could not start git', 0) unless $pid;
	close $in if $in;
	my $out = do { local $/; <$fh> };
	close $fh;
	waitpid($pid, 0);
	my $ok = ($? == 0) ? 1 : 0;
	$out = '' unless defined $out;
	$out =~ s/\s+/ /g;
	$out =~ s/^ //;
	$out = substr($out, 0, 300);
	return ($out, $ok);
};

# The filesystem name for one conversation's worktree: the same sanitiser the
# run record uses, so a title can never climb out of .worktrees. The fallback is
# `coding`, exactly as coding_run_current does it.
our $coding_conversation_slug = sub {
	my ($conversation) = @_;
	$conversation = 'coding' unless defined $conversation && length $conversation;
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	return $conversation;
};

# The worktree one conversation writes in: ~/jawnos/.worktrees/coding-<name> on
# agent/coding-<name> from origin/working (the coding night's pattern). Two
# agents cannot share a checkout, so this is the second line of defence after
# the enqueue guard. Returns the path, or dies with a one-line reason the run
# reports. It never falls back to the primary checkout: that is the collision
# this exists to prevent.
our $coding_conversation_repo = sub {
	my ($conversation) = @_;
	my $slug = $coding_conversation_slug->($conversation);
	my $folder = &coding_conversation_folder($conversation);
	# A folder that is not a git repository has no history to branch from, so the
	# run works in it directly. A git folder (or a subfolder of one) gets a
	# worktree from that repository, which is the collision protection.
	my ($primary, $is_git) = $coding_git_run->('git', '-C', $folder, 'rev-parse', '--show-toplevel');
	$primary = '' unless defined $primary;
	$primary =~ s/^\s+|\s+$//g;
	return $folder unless $is_git && length $primary && -d $primary;
	my $default_repo = &subs::home('~/jawnos');
	# The nightly tree branches from origin/working. Another repository has no such
	# remote convention, so its worktree starts at the commit it is on now --
	# unless the project registry names its base ref, which is then fetched
	# best-effort and used when it resolves.
	my $project = eval { &subs::coding_project_for_path($primary) } || {};
	my $project_base = (ref $project eq 'HASH') ? ($project->{'base_ref'} || '') : '';
	my $default = ($primary eq $default_repo
		|| ((($project->{'kind'} || '') eq 'jawnos') && (($project->{'path'} || '') eq $primary))) ? 1 : 0;
	my $scope = $default ? '' : '-' . substr(Digest::SHA::sha1_hex($primary), 0, 8);
	my $base = "$primary/.worktrees";
	my $path = "$base/coding-$slug$scope";
	# A worktree added earlier is reused as it is: its branch may hold work that
	# has not landed yet, and throwing it away would lose it.
	return $path if -e "$path/.git";
	unless (-d $base) {
		File::Path::make_path($base);
	}
	die "could not create the worktree folder $base\n" unless -d $base;
	my $branch = "agent/coding-$slug$scope";
	# Two jobs may start conversations at the same moment; git's own locks make
	# a concurrent `worktree add` fail, so creation waits on one small lock. A
	# read-only base just proceeds without it rather than refusing the work.
	my $lock_fh;
	if (open($lock_fh, '>>', "$base/.coding-worktree.lock")) {
		require Fcntl;
		eval { flock($lock_fh, Fcntl::LOCK_EX()) };
	}
	# Another job may have made it while this one waited.
	if (-e "$path/.git") {
		if ($lock_fh) {
			eval { flock($lock_fh, Fcntl::LOCK_UN()) };
			close $lock_fh;
		}
		return $path;
	}
	my $base_ref = 'HEAD';
	if ($default) {
		# Best effort: a fetch that cannot reach the network must not stop the run.
		$coding_git_run->('git', '-C', $primary, 'fetch', 'origin', 'working');
		$base_ref = 'origin/working';
	}
	elsif (length $project_base && $project_base ne 'HEAD') {
		my $remote_branch = $project_base;
		$remote_branch =~ s/^origin\///;
		$coding_git_run->('git', '-C', $primary, 'fetch', 'origin', $remote_branch);
		my (undef, $has_ref) = $coding_git_run->('git', '-C', $primary, 'rev-parse', '--verify', '--quiet', $project_base);
		if ($has_ref) {
			$base_ref = $project_base;
		}
		else {
			my (undef, $has_head) = $coding_git_run->('git', '-C', $primary, 'rev-parse', '--verify', 'HEAD');
			unless ($has_head) {
				if ($lock_fh) {
					eval { flock($lock_fh, Fcntl::LOCK_UN()) };
					close $lock_fh;
				}
				return $folder;
			}
		}
	}
	else {
		# A repository with no commit yet has nothing to branch from; work in it in
		# place rather than refusing the task.
		my (undef, $has_head) = $coding_git_run->('git', '-C', $primary, 'rev-parse', '--verify', 'HEAD');
		if (!$has_head) {
			if ($lock_fh) { eval { flock($lock_fh, Fcntl::LOCK_UN()) }; close $lock_fh; }
			return $folder;
		}
	}
	my (undef, $have_branch) = $coding_git_run->(
		'git', '-C', $primary, 'show-ref', '--verify', '--quiet', "refs/heads/$branch");
	my ($out, $ok);
	if ($have_branch) {
		($out, $ok) = $coding_git_run->('git', '-C', $primary, 'worktree', 'add', $path, $branch);
	}
	else {
		($out, $ok) = $coding_git_run->(
			'git', '-C', $primary, 'worktree', 'add', $path, '-b', $branch, $base_ref);
	}
	if ($lock_fh) {
		eval { flock($lock_fh, Fcntl::LOCK_UN()) };
		close $lock_fh;
	}
	unless ($ok) {
		die "could not create the worktree $path" . (length $out ? ": $out" : '') . "\n";
	}
	return $path;
};

# The Minion task. Runs in perl/Coding.pl; anything it writes for the panel is
# a state snapshot, and its one observable side effect on failure is a failed
# job plus a state row saying why.
sub coding_run_job {
	my ($job, $data) = @_;
	my $id = $job->id;
	$data = {} unless ref $data eq 'HASH';
	my $conversation = $data->{'conversation'} || 'coding';
	$conversation =~ s/[^A-Za-z0-9_-]//g;
	$conversation = 'coding' unless length $conversation;
	my $task = $data->{'task'} // '';
	my $note_uuid = $data->{'note_uuid'} // '';
	$note_uuid =~ s/[^A-Za-z0-9_-]//g;
	my $pen_uuid = $data->{'pen_uuid'} // '';
	$pen_uuid =~ s/[^A-Za-z0-9_-]//g;
	# A long thread is compacted before this run's own state goes active, while
	# the queue's `queued` state is the only marker. A failure leaves the thread
	# as it was; the run still starts.
	my $auto_compact = '';
	my $prior = &Manager::coding_conversation_load($conversation);
	if (&coding_compact_wanted($prior)) {
		my $result = eval { &subs::coding_conversation_compact($conversation, { force => 1 }) };
		if (ref $result eq 'HASH' && $result->{'ok'}) {
			$auto_compact = ($result->{'before'} // 0) . ' turns into '
				. ($result->{'after'} // 0) . ' before this run started';
		}
	}
	my $access = &subs::coding_conversation_access($conversation);
	# A terse follow-up inherits this thread's last phase: keyword guessing
	# flipped write threads read-only when the person just said "go ahead".
	my $phase_key = eval { &coding_conversation_key($conversation) } // '';
	my $prev_phase = length $phase_key
		? (eval { &coding_conv_setting('coding_phase_', $phase_key) } // '') : '';
	my $phase = &subs::coding_task_phase($task, $prev_phase);
	# The phase is written back below, after the model check: nothing before
	# that point may write a setting (a first write can load modules whose
	# reads the config below has not made yet).
	my $state = {
		run          => $id + 0,
		conversation => $conversation,
		task         => $task,
		state        => 'active',
		steps        => [],
		access       => $access,
		phase        => $phase,
		( length $auto_compact ? ( compacted => $auto_compact ) : () ),
		semantic_mode => (eval { &coding_semantic_mode() } // ''),
		( length $note_uuid ? ( note_uuid => $note_uuid ) : () ),
		# The build this run started on. A bump does not touch it: the worker
		# keeps its build until the run ends, so the panel can tell a held run
		# from one that is simply slow. The finish overwrites it with the build
		# the run ended on, and by then nothing is waiting.
		version      => &subs::jawn_version(),
		( length $pen_uuid ? ( pen_uuid => $pen_uuid ) : () ),
		started      => &subs::rightNow(),
		updated      => &subs::rightNow(),
	};
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $conversation, $state);

	my $final = '';
	my $error = '';
	eval {
		# This run writes only in its own worktree. Set before the model loop and
		# before any tool, so every coding_path, the review and the commit resolve
		# there; a failure to create it becomes the run's error, never a silent
		# fall back to the shared checkout.
		$subs::coding_repo_override = $coding_conversation_repo->($conversation);
		my $child_max = &coding_child_max_setting();
		my $child_note = $child_max > 0
			? "\nYou may use at most $child_max subagents in this run; use them only for self-contained work."
			: "\nDo not use subagents in this run.";
		my $config = &subs::coding_conversation_config($conversation);
		my $model = $config->{'model'} // '';
		my $fallback = $config->{'fallback'} // '';
		my $thinking = &subs::coding_conversation_thinking($config);
		die "No Coding model is set (Configure \x{2192} Platform).\n" unless length $model;
		$state->{'model'} = $model;
		# This thread's privacy scope: one stable id shared with its subagents
		# and tool calls, so the sealed placeholder vault keeps the same tokens
		# across calls and across processes.
		my $privacy_scope = &coding_privacy_scope($conversation);
		my $claim_agent = &coding_claim_agent($privacy_scope);
		my $claim_common = eval {
			&subs::claim_message_common_dir(
				defined $subs::coding_repo_override && length $subs::coding_repo_override
					? $subs::coding_repo_override : &subs::coding_repo());
		} // '';
		my $claim_cache = {};
		# The claim lease: every turn and every long tool wait refreshes the
		# pulse of the claim this thread holds, so a crashed or disconnected run
		# stops pulsing and its claim goes stale at the lease instead of the 12h
		# hard TTL. Throttled to 20s; a no-op when the thread holds no claim.
		my $claim_pulse_at = 0;
		my $claim_pulse = sub {
			my ($what) = @_;
			return 0 unless length $claim_common && length $claim_agent;
			my $now = time();
			return 0 if $claim_pulse_at > 0 && $now - $claim_pulse_at < 20;
			$claim_pulse_at = $now;
			my $ok = 0;
			if (defined &subs::claim_pulse_touch) {
				my $r = eval { &subs::claim_pulse_touch($claim_common, agent => $claim_agent,
					tool => (defined $what && length $what ? $what : 'coding')) };
				$ok = ref $r eq 'HASH' && $r->{'ok'} ? 1 : 0;
			}
			return $ok;
		};
		# The prior thread tells us whether this is a first ask or a follow-up. A
		# follow-up already has the context, so the new hint is for a vague first
		# ask; the carried window below decides if the prior hint stays.
		my $remembered = &Manager::coding_conversation_load($conversation);
		my $turns = ref $remembered eq 'ARRAY' ? scalar @$remembered : 0;
		# The store keeps up to 200 turns; the prompt only needs the recent thread,
		# so an old conversation cannot grow the model call without bound. A
		# carried window already holds the thread it was captured from.
		# A follow-up run starts from the previous run's carried window, not
		# from the thread alone: its prompt then extends the last request byte
		# for byte, so the provider's prefix cache reaches the prior pass and
		# the observations that pass gathered stay in the prompt. A compaction,
		# a forgotten thread, or a window too far behind falls back to the
		# recent thread. Read it before the system prompt, so a follow-up can
		# carry the prior pass's system hint too.
		my $carried = eval { &subs::agent_store_window_load($conversation) };
		my ($thread_lines, $window_turns, $window_used) = &coding_thread_lines($carried, $remembered, $task);
		# The system prompt is built once for the run. Its only changing line used
		# to be the clock; that moved to the instruction beside the history, so the
		# prefix every turn sends is byte-identical and a provider can cache it.
		#
		# The full protocols ride every call. A digest after the first call saved
		# tokens on paper, but changing the head mid-run made the provider re-read
		# the whole prefix; a stable head is append-only from call one, which is the
		# cheaper trade now that the file is cached.
		my $system_full = &Manager::coding_system_prompt($conversation, { phase => $phase }) . $child_note;
		# Automatic retrieval: the prompt switch is separate from the semantic
		# tool, and code_index_context self-gates on it. An empty block (off, no
		# index, no match) leaves the prompt unchanged. When a carried window is
		# used, the follow-up reuses the hint that window's system prompt carried:
		# dropping it would change the head on the boundary call and miss the
		# whole carried prefix the window was saved to hit.
		my $semantic_hint = '';
		if (eval { &subs::coding_semantic_hint_wanted($task, $turns) }) {
			my $hint = eval { &subs::code_index_context($task, { repo => $subs::coding_repo_override, limit => 4 }) };
			$semantic_hint = $hint if defined $hint && !ref $hint && length $hint;
		}
		elsif ($window_used && ref $carried eq 'HASH'
			&& defined $carried->{'system_hint'} && !ref $carried->{'system_hint'}
			&& length $carried->{'system_hint'}) {
			$semantic_hint = $carried->{'system_hint'};
		}
		$system_full .= "\n" . $semantic_hint if length $semantic_hint;
		# The window is sized to the role's context. The system prompt and the
		# output budget are spent from num_ctx too, so only what is left may
		# carry the history; the full prompt is what it is sized against
		# because the first call sends that. A model whose window this house
		# cannot know keeps the fixed fallback. A known window carries the whole
		# run append-only, the way OpenCode and Zed send a conversation: the
		# provider's prefix cache makes the full history cheaper than a truncated
		# one that misses the cache, and compaction waits for a real overflow.
		my $window_cap = &coding_window_cap_for($model, length $system_full, $thinking);
		my $window_keep_from = 0;
		# The history text the last call sent. The pass hands it to the next run
		# in this thread, so its observations (and the provider's cache) survive.
		my $history_sent = '';
		# The same window as its logical records; see agent_store_window_save.
		my $history_lines;
		# The thinking level of that same call. The window keeps it so the next
		# pass can start in the same provider cache slot instead of flipping.
		my $history_thinking = '';
		my @lines = @{$thread_lines};
		# The ask joins the thread before the model runs, not only at the end: a
		# worker that dies mid-run (a reboot, a kill) must leave the task visible
		# to another device, and the rail must list a new conversation while it is
		# still going. The final save appends the answer to these same turns.
		push @{$remembered}, { role => 'user', content => $task, run_id => $id };
		&Manager::coding_conversation_save($conversation, $remembered);
		# Naming is a model call, and a run must not die before its first turn
		# because a title could not be made. The turns are already durable; the
		# final note retries the name when the run ends.
		eval { &Manager::agent_registry_note('coding', $conversation, $remembered) };
		my %touched;
		# A conversation worktree can already hold a previous run's uncommitted
		# files; they belong to this conversation, so the verifier, the review
		# and the commit see them. A linked worktree only (its .git is a file):
		# the primary checkout and a person's own repo keep their WIP out.
		if (defined $subs::coding_repo_override && length $subs::coding_repo_override
			&& -f "$subs::coding_repo_override/.git") {
			%touched = %{ &coding_worktree_touched($subs::coding_repo_override) };
		}
		my @steps;
		if (length $auto_compact) {
			push @steps, {
				action      => { action => 'compact' },
				observation => "Compacted the earlier thread into a handoff note ($auto_compact).",
			};
		}
		my $master = $ENV{JAWNOS_MASTER_PID} || 0;
		my $tries = 0;
		# Consecutive turns that only read (or checked) since the last write.
		# Past the survey budget the instruction says to write, and a read-only
		# reply is refused rather than executed.
		my $read_streak = 0;
		my $last_action;
		my %think_state;
		my $last_call_thinking;
		my $last_window_elided = 0;
		# Keep the run's stable prefix (system + the history the last call sent)
		# beside the turn loop: a long command, a review wait, or a tool that runs
		# another model can leave the KV/prefix cache cold before the next turn.
		# The ping replays that prefix with a tiny tail, throttled by last_warm.
		my ($keep_system, $keep_history, $keep_thinking) = ($system_full, '', '');
		my $last_warm = Time::HiRes::time();
		# The provider's own ping interval (0 disables pings for this provider).
		my $ping_seconds = eval { &subs::ai_model_ping_seconds($model) };
		$ping_seconds = $coding_ping_seconds
			unless defined $ping_seconds && $ping_seconds =~ /^\d+$/;
		my $ping_run = sub {
			my ($why, $force) = @_;
			$why = defined $why && !ref $why ? "$why" : '';
			# The long tool wait calls this tick every loop; pulsing the claim
			# here is what keeps a long test suite's lease alive without a model
			# call (the model ping below stays disabled when its interval is 0).
			$claim_pulse->(length $why ? "long:$why" : 'long');
			return 0 if $ping_seconds <= 0;
			return 0 unless length $keep_history || length $keep_system;
			my $now = Time::HiRes::time();
			return 0 if !$force && !&coding_ping_due($last_warm, $now, $ping_seconds);
			$last_warm = $now;
			return &coding_model_ping($model, $keep_system, $keep_history, $keep_thinking,
				{ run => $id, why => $why, privacy_scope => $privacy_scope });
		};
		# The carried window also carries the level its last call ran at: start
		# this pass in that slot, so its first request extends the predecessor in
		# both bytes and options. One log line names the slot, so a boundary that
		# still misses can be told from an eviction.
		if ($window_used && ref $carried eq 'HASH') {
			$think_state{'first'} = $carried->{'thinking'}
				if exists $carried->{'thinking'} && defined $carried->{'thinking'}
					&& !ref $carried->{'thinking'};
			eval { &subs::log_writer('coding run ' . $id . ': pass window of run '
				. ($carried->{'run'} // '?') . ' continues in thinking slot '
				. (length($carried->{'thinking'} // '') ? $carried->{'thinking'} : 'none')) };
		}
		my $survey_refusals = 0;
		# Consecutive replies with no usable JSON action (empty or cut off).
		# The third in a row ends the run; the second forces thinking off,
		# because reasoning can eat the output budget and cut the JSON.
		my $parse_fail_streak = 0;
		my $force_no_thinking = 0;
		my ($batch_bounced, $batch_seen) = (0, 0);
		# The lookup state is per run: %lookup_state is the bounce's own memory
		# ({once, "name:X"}), %located_name the names that have been through
		# locate. They replace the old once-per-run flag, which one locate
		# satisfied before a hundred greps.
		my %lookup_state;
		my %located_name;
		# Refused verbs per run, so a second refusal of the same tool ends the
		# run instead of being retried.
		my %refused_verb;
		# The turns that staged something for the person's yes. Their steps stay
		# verbatim in the model window while the cap allows: a pending yes is
		# answered against the action that asked, and a one-line summary would
		# not carry the command.
		my %staged_turn;
		# The trim is logged once per run: a run that keeps eliding would
		# otherwise write the same line every turn.
		my $window_logged = 0;
		# The live answer is for the wait, not for the record: each turn starts
		# it empty, the sink below rewrites `current` while the model writes, and
		# the step that follows replaces it.
		my ($live_text, $live_reasoning, $last_live) = ('', '', undef);
		my $live_tail = sub {
			my $text = defined $_[0] ? "$_[0]" : '';
			return $text if length($text) <= $coding_live_bytes;
			return '…' . substr($text, -$coding_live_bytes);
		};
		my $turn_max = &coding_run_turn_max();
		my ($survey_soft, $survey_hard) = &coding_survey_limits($conversation);
		if (length $phase_key) {
			eval {
				&subs::setting_setter({
					app => '__president', setting => 'coding_phase_' . $phase_key,
					value => $phase, device => 'all',
				});
			};
		}
		while ($tries++ < $turn_max) {
			# The master owns this process. If it was SIGKILLed, there is
			# nobody left to report to; stop between steps rather than keep
			# changing the tree for a house that is gone.
			if ($master && !kill(0, $master)) { $error = 'the master that owns this worker is gone'; last; }
			$claim_pulse->('turn');
			if (&coding_run_cancel_requested($id)) { $final = 'Stopped at your request.'; last; }
			my $fresh = &coding_run_state_load($id);
			# A steer waits for the step to finish, then joins the conversation
			# as a user turn: the model reads it on its next call and the run
			# keeps its place instead of starting over. @lines is the history
			# the next request sends, so appending here is what a turn does.
			if (ref $fresh->{'steer'} eq 'ARRAY' && @{$fresh->{'steer'}}) {
				my @notes = @{$fresh->{'steer'}};
				$fresh->{'steer'} = [];
				# the local copy is cleared too, so a later save of $state does
				# not put these notes back and have the run read them twice
				$state->{'steer'} = [];
				foreach my $note (@notes) {
					my $word = ref $note eq 'HASH' ? ($note->{'text'} // '') : "$note";
					next unless length $word;
					push @lines, 'USER: ' . $word;
					push @lines, 'INSTRUCTION: That message arrived while you were working. Read it, change what you are doing to match it, and carry on the same task in this run; do not start over.';
					$state->{'steers'} = ($state->{'steers'} || 0) + 1;
				}
				&coding_run_state_save($id, $fresh);
				&coding_run_push($id, $conversation, $fresh);
			}
			# What the poller shows while the model is answering.
			$live_text = '';
			$live_reasoning = '';
			$last_live = undef;
			my %live_started;
			my $sink = sub {
				my ($kind, $piece) = @_;
				return unless defined $piece && length $piece;
				my $what = (($kind // 'text') eq 'reasoning') ? 'reasoning' : 'text';
				if ($what eq 'reasoning') { $live_reasoning .= $piece }
				else { $live_text .= $piece }
				# The first slice of each half shows at once; after that the live
				# save/push is held to one every two seconds, because each one
				# rewrites the whole state (steps included) and the panel only
				# needs the line to move.
				my $first = !$live_started{$what}++;
				my $now = &subs::rightNow();
				return if !$first && defined $last_live && ($now - $last_live) < 2000;
				$last_live = $now;
				$state->{'current'} = {
					state          => 'thinking',
					live_text      => $live_tail->($live_text),
					live_reasoning => $live_tail->($live_reasoning),
					at             => $now,
				};
				$state->{'updated'} = $now;
				&coding_run_state_save($id, $state);
				&coding_run_push($id, $conversation, $state);
			};
			my $empty_retry = 0;
			my $parse_retry = 0;
			$state->{'current'} = { state => 'thinking', at => &subs::rightNow() };
			$state->{'updated'} = &subs::rightNow();
			&coding_run_state_save($id, $state);
			&coding_run_push($id, $conversation, $state);
			# History and the reply instruction are two messages on purpose: the
			# history grows only at its tail each turn, so it is a strict prefix of
			# the next turn's request and the provider's cache reaches it. The
			# instruction carries the clock and stays outside that prefix.
			#
			# A model call is timed as it is made: the stats line reads output
			# tokens against this time, so tok/s is generation speed rather than
			# the whole run's wall clock (which includes tools and review waits).
			my $timed_model = sub {
				my $t0 = Time::HiRes::time();
				my ($p, $e) = &subs::ai_chat_parts_with_fallback(@_);
				$last_warm = Time::HiRes::time();
				$state->{'model_ms'} = ($state->{'model_ms'} || 0)
					+ int((Time::HiRes::time() - $t0) * 1000);
				return ($p, $e);
			};
			# The window is rebuilt at each call so a retry's INSTRUCTION is in
			# it, the same way the old whole-stream send behaved. Nothing durable
			# is dropped: @lines and the state's steps keep the run entire.
			#
			# One trim is counted per turn, not per call: a turn can call the
			# model three times (an empty retry, a parse retry) and counting
			# each would triple what the same history saved, while the first
			# call is the one the turn's history actually cost.
			my $window_counted = 0;
			my $window_now = sub {
				my $w = &coding_model_window(\@lines, { protect => [ keys %staged_turn ], cap => $window_cap, keep_from => $window_keep_from });
				$window_keep_from = $w->{'keep_from'} if defined $w->{'keep_from'};
				$history_sent = $w->{'text'};
				$history_lines = $w->{'lines'} if ref $w->{'lines'} eq 'ARRAY';
				if ($w->{'trimmed'} && !$window_counted++) {
					$state->{'window_trim'} = &coding_window_trim_note(
						$state->{'window_trim'}, $w->{'full_chars'}, $w->{'chars'});
					$state->{'updated'} = &subs::rightNow();
					&coding_run_state_save($id, $state);
				}
				if ($w->{'trimmed'} && !$window_logged) {
					$window_logged = 1;
					eval { &subs::log_writer('coding run ' . $id . ': model window trimmed to '
						. $w->{'chars'} . ' of ' . $w->{'steps'} . ' steps ('
						. $w->{'elided'} . ' elided'
						. ($w->{'omitted'} ? ', ' . $w->{'omitted'} . ' omitted' : '')
						. ($w->{'capped'} ? ', capped' : '')
						. '); the run record keeps every step') };
				}
				return $w;
			};
			my $system = $system_full;
			my $survey_note = &coding_survey_note($read_streak, $survey_soft, $survey_hard);
			my $turn_thinking = &coding_thinking_for_turn($thinking, $last_action, $read_streak, $survey_soft, \%think_state);
			# After two unusable replies, reasoning may be what cut the JSON:
			# spend no more of the output budget on it.
			$turn_thinking = '' if $force_no_thinking;
			$history_thinking = $turn_thinking;
			my $call_win = $window_now->();
			$keep_system = $system;
			$keep_history = $call_win->{'text'};
			$keep_thinking = $turn_thinking;
			# Why this call is expected to hit or miss the prefix cache. It rides
			# the call options and is only logged when the reported hit is poor,
			# so a residual miss can be told from an eviction without another run.
			my $cache_note;
			if ($tries == 1) {
				$cache_note = $window_used
					? 'continuation first call, slot ' . (length $history_thinking ? $history_thinking : 'none')
					: 'new conversation first call';
			}
			elsif (defined $last_call_thinking && $turn_thinking ne $last_call_thinking) {
				$cache_note = 'thinking slot change (' . (length $last_call_thinking ? $last_call_thinking : 'none')
					. ' -> ' . (length $turn_thinking ? $turn_thinking : 'none') . ')';
			}
			elsif (($call_win->{'elided'} // 0) > $last_window_elided) {
				$cache_note = 'window compacted';
			}
			else {
				$cache_note = 'next turn';
			}
			$last_call_thinking = $turn_thinking;
			$last_window_elided = $call_win->{'elided'} // 0;
			my ($parts, $err) = $timed_model->(
				$model, $fallback,
				[ { role => 'system', content => $system },
				  { role => 'user', content => $call_win->{'text'} },
				  { role => 'user', content => (length $survey_note ? $survey_note . "\n\n" : '') . "Reply with one actions-batch of every independent read you need next (up to 6 read-only actions your tool list lets you batch). Send a single action only when exactly one read is needed, or when the action spawns an agent or ends the turn (say/done) - those always go alone. write, patch, test, run and terminal commands may batch: they run in order, each still checked (a destructive terminal still waits for its yes unless the thread auto-approves), and if any item is refused the batch's writes roll back.\n\n" . &coding_turn_note($tries, $turn_max) . "\n" . &coding_time_line() } ],
				$turn_thinking, 'coding_assistant', { on_delta => $sink, run => $id, json => 1, cache_note => $cache_note, privacy_scope => $privacy_scope }
			);
			my $text = &subs::ai_parts_text($parts, 'text');
			my $reasoning = &subs::ai_parts_text($parts, 'reasoning');
			# A thinking model can spend the turn on its reasoning and return no
			# text. One retry with thinking forced off gives it the chance to land
			# the JSON action; the first answer's reasoning is kept for the panel.
			my $first_reasoning = $reasoning;
			if (($err || !defined $text || !length $text) && !$empty_retry) {
				$empty_retry = 1;
				push @lines, 'INSTRUCTION: The previous reply contained no JSON action. Reply with the single next JSON action object now, and nothing else.';
				$history_thinking = '';
				$last_call_thinking = '';
				my $retry_win = $window_now->();
				$keep_system = $system;
				$keep_history = $retry_win->{'text'};
				$keep_thinking = '';
				($parts, $err) = $timed_model->(
					$model, $fallback,
					[ { role => 'system', content => $system },
					  { role => 'user', content => $retry_win->{'text'} },
					  { role => 'user', content => (length $survey_note ? $survey_note . "\n\n" : '') . "Reply with one actions-batch of every independent read you need next (up to 6 read-only actions your tool list lets you batch). Send a single action only when exactly one read is needed, or when the action spawns an agent or ends the turn (say/done) - those always go alone. write, patch, test, run and terminal commands may batch: they run in order, each still checked (a destructive terminal still waits for its yes unless the thread auto-approves), and if any item is refused the batch's writes roll back.\n\n" . &coding_turn_note($tries, $turn_max) . "\n" . &coding_time_line() } ],
					'', 'coding_assistant', { on_delta => $sink, run => $id, json => 1, num_predict => 16384, cache_note => 'retry (thinking off, raised output)', privacy_scope => $privacy_scope }
				);
				$text = &subs::ai_parts_text($parts, 'text');
				$reasoning = &subs::ai_parts_text($parts, 'reasoning');
				$reasoning = $first_reasoning if !length $reasoning;
			}
			if ($err || !defined $text || !length $text) {
				$error = $err || 'the model returned nothing';
				my $failed = { action => { action => 'error' }, observation => $error };
				$failed->{'reasoning'} = &coding_reasoning_view($reasoning) if length $reasoning;
				push @steps, $failed;
				my $why = "Your reply contained no JSON action, so no action ran ($error). Reply with the single next JSON action object now, and nothing else.";
				push @lines, 'ACTION: ' . (defined $text ? $text : '');
				push @lines, 'OBSERVATION: ' . $why;
				$parse_fail_streak++;
				$force_no_thinking = 1 if $parse_fail_streak >= 2;
				# Three unusable replies in a row end the run, like the
				# survey-refusal stop: by the third, thinking was already
				# forced off, so another turn would only spend the budget.
				if ($parse_fail_streak >= 3) {
					$state->{'steps'} = \@steps;
					$state->{'stop_reason'} = 'incomplete JSON action three times in a row';
					$state->{'updated'} = &subs::rightNow();
					&coding_run_state_save($id, $state);
					&coding_run_push($id, $conversation, $state);
					$final = 'I stopped: the model repeatedly returned an incomplete JSON action, so no further action ran. The work so far is in the handoff below.';
					$error = '';
					last;
				}
				if ($tries < $turn_max) {
					$state->{'current'} = { state => 'thinking', at => &subs::rightNow() };
					$state->{'updated'} = &subs::rightNow();
					&coding_run_state_save($id, $state);
					&coding_run_push($id, $conversation, $state);
					next;
				}
				last;
			}
			my $action = &coding_parse_action($text);
			# A reply that is an attempted action but is cut off (a provider output
			# limit, a dropped stream) is not a final answer. Retry once with thinking
			# off, a terse instruction and the raised 16384-token output budget
			# (num_predict above, honoured by every provider in ai_chat_raw), so
			# the retry is not cut off at the same ceiling; if it still does not
			# parse, record an error rather than saving the fragment as the answer.
			if (!$action && !$parse_retry && &coding_looks_like_action($text)) {
				$parse_retry = 1;
				push @lines, 'INSTRUCTION: Your previous reply was not one complete JSON action object. Do not use XML or tool-call tags. Reply with exactly one complete action object (a batch of read-only actions counts as one), on one line, and nothing else.';
				$history_thinking = '';
				$last_call_thinking = '';
				my $retry_win = $window_now->();
				$keep_system = $system;
				$keep_history = $retry_win->{'text'};
				$keep_thinking = '';
				($parts, $err) = $timed_model->(
					$model, $fallback,
					[ { role => 'system', content => $system },
					  { role => 'user', content => $retry_win->{'text'} },
					  { role => 'user', content => (length $survey_note ? $survey_note . "\n\n" : '') . "Reply with one actions-batch of every independent read you need next (up to 6 read-only actions your tool list lets you batch). Send a single action only when exactly one read is needed, or when the action spawns an agent or ends the turn (say/done) - those always go alone. write, patch, test, run and terminal commands may batch: they run in order, each still checked (a destructive terminal still waits for its yes unless the thread auto-approves), and if any item is refused the batch's writes roll back.\n\n" . &coding_turn_note($tries, $turn_max) . "\n" . &coding_time_line() } ],
					'', 'coding_assistant', { on_delta => $sink, run => $id, json => 1, num_predict => 16384, cache_note => 'retry (thinking off, raised output)', privacy_scope => $privacy_scope }
				);
				$text = &subs::ai_parts_text($parts, 'text');
				$reasoning = &subs::ai_parts_text($parts, 'reasoning');
				$reasoning = $first_reasoning if !length $reasoning;
				$action = &coding_parse_action($text) unless $err || !defined $text || !length $text;
			}
			unless ($action) {
				# Invalid JSON does not stop the thread at once: the reply goes
				# into the history, the agent is told what was wrong, and the
				# loop gives it another turn to send one correct action object.
				# But three in a row (the second already forced thinking off,
				# since reasoning can eat the output budget and cut the JSON)
				# end the run gracefully instead of burning the whole budget.
				if (&coding_looks_like_action($text)) {
					$error = $err || 'the model returned an incomplete JSON action';
					my $why = "Your reply was not valid JSON, so no action ran ($error). Reply with exactly one complete action object (a batch of read-only actions counts as one), on one line, and nothing else.";
					my $failed = { action => { action => 'error' }, observation => $why };
					$failed->{'reasoning'} = &coding_reasoning_view($reasoning) if length $reasoning;
					push @steps, $failed;
					push @lines, 'ACTION: ' . $text;
					push @lines, 'OBSERVATION: ' . $why;
					$parse_fail_streak++;
					$force_no_thinking = 1 if $parse_fail_streak >= 2;
					if ($parse_fail_streak >= 3) {
						$state->{'steps'} = \@steps;
						$state->{'stop_reason'} = 'incomplete JSON action three times in a row';
						$state->{'updated'} = &subs::rightNow();
						&coding_run_state_save($id, $state);
						&coding_run_push($id, $conversation, $state);
						$final = 'I stopped: the model repeatedly returned an incomplete JSON action, so no further action ran. The work so far is in the handoff below.';
						$error = '';
						last;
					}
					if ($tries < $turn_max) {
						$state->{'current'} = { state => 'thinking', at => &subs::rightNow() };
						$state->{'updated'} = &subs::rightNow();
						&coding_run_state_save($id, $state);
						&coding_run_push($id, $conversation, $state);
						next;
					}
				}
				else { $final = $text; }
				last;
			}
			# A parsed action clears any earlier failure: a stale $error must
			# not land in the state when the run later finishes cleanly.
			$error = '';
			$parse_fail_streak = 0;
			$force_no_thinking = 0;
			# A Stop pressed while the model was thinking must not be erased by
			# the save at the foot of this turn. The durable flag is checked, not
			# only this snapshot's copy.
			if (&coding_run_cancel_requested($id)) { $final = 'Stopped at your request.'; last; }
			# The turn is over; the live line must not linger on the step that
			# replaces it. The step keeps the reasoning the way it always has.
			if (ref $state->{'current'} eq 'HASH') {
				delete $state->{'current'}{'live_text'};
				delete $state->{'current'}{'live_reasoning'};
			}
			# What the poller shows while the tool is running.
			$state->{'current'} = { state => 'acting', action => $action, at => &subs::rightNow() };
			$state->{'updated'} = &subs::rightNow();
			&coding_run_state_save($id, $state);
			&coding_run_push($id, $conversation, $state);
			my $obs;
			my @children;
			my @batch_steps;
			my $stop_after = '';
			# Set when the person said yes to a staged terminal command, so the
			# step's audit record says it was approved rather than run silently.
			my $terminal_confirmed = 0;
			# How long the tool ran, for the frame's foot. Each batch item carries
			# its own time; a single action (or a subagent batch) uses the whole
			# block's.
			my $tool_t0 = Time::HiRes::time();
			# Only the tools this run offers may be used. A name outside the
			# list is refused for the step with the allowed verbs named, and the
			# same refusal twice ends the run instead of looping: the model is
			# told to answer with done rather than ask again.
			my ($gate_ok, $gate_verb, $gate_text) = &subs::coding_tool_gate($action, $access, $phase);
			my $gated = $gate_ok ? 0 : 1;
			# A write task that has spent its survey budget gets no more looks.
			# The refusal is the turn's observation, so the next instruction
			# says to write; a patch or write resets the budget at the foot.
			my $survey_refused = '';
			if (!$gated && $phase eq 'write' && $read_streak >= $survey_hard
				&& &coding_action_read_only($action)) {
				$survey_refused = "refused: the survey budget is spent ($read_streak turns without a write). Read-only actions (including terminal) are closed for this task; write or patch with what you have, or reply done and say what is still missing.";
			}
			my $refused_step_verb = '';
			my $stopped_verb = '';
			if ($gated) {
				$refused_step_verb = $gate_verb;
				$obs = $gate_text;
				$stopped_verb = $gate_verb if &subs::coding_tool_gate_record(\%refused_verb, $gate_verb);
				$state->{'refused_tools'} = { %refused_verb };
				$state->{'updated'} = &subs::rightNow();
			}
			if ($gated) { }
			elsif (length $survey_refused) { $obs = $survey_refused; }
			elsif (($action->{'action'} // '') eq 'agent') {
				my @tasks = &coding_action_tasks($action);
				# A reply with two hundred tasks must not fill the run state: keep
				# only what the run could ever start, and say what was not tried.
				my $extra = 0;
				if (scalar @tasks > $child_max + 1) {
					$extra = scalar(@tasks) - ($child_max + 1);
					@tasks = @tasks[ 0 .. $child_max ];
				}
				my $children = $state->{'children'} // 0;
				# Only the tasks the run has room for may start; the rest are told
				# why, rather than dropped without a word.
				my (@run, @over);
				foreach my $t ( @tasks ) {
					if (&coding_child_limit_ok(0, $children + scalar(@run), $child_max)) { push @run, $t }
					else { push @over, $t }
				}
				# A batch that cannot run whole runs not at all: half the work done,
				# with no way to tell which half, is worse than a plain refusal.
				my $clash = &coding_child_batch_clash(\@run);
				if (length $clash) {
					push @children, &coding_child_refused($_, $clash) foreach @run;
					@run = ();
				}
				if (@run) {
					$state->{'children'} = $children + scalar(@run);
					my $batch_total = scalar @run;
					my @progress;
					# A batch is work in progress, not one silent action: the panel is
					# told how many are running, how many have finished, and what each
					# finished one said.
					$state->{'current'} = { state => 'subagents', total => $batch_total, done => 0, children => [], at => &subs::rightNow() }
						if $batch_total > 1;
					&coding_run_state_save($id, $state);
					&coding_run_push($id, $conversation, $state);
					my $batch = &coding_run_subagents(\@run, {
						model        => $model,
						fallback     => $fallback,
						thinking     => $thinking,
						parent_task  => $task,
						depth        => 0,
						tree_left    => $coding_child_tree_max,
						count        => $children,
						max          => $child_max,
						run          => $id,
						privacy_scope => $privacy_scope,
						conversation => $conversation,
						phase        => $phase,
						system       => $system_full,
						state        => $state,
						on_child    => sub {
							my ($r, $slot) = @_;
							my $failed = (($r->{'error'} // '') ne '') ? 1 : 0;
							my $said = $failed ? 'failed: ' . $r->{'error'}
								: (length($r->{'final'} // '') ? $r->{'final'} : 'done');
							my $where = defined $slot ? $slot : scalar(@progress);
							$progress[$where] = {
								slot    => $where,
								task    => substr(($r->{'task'} // ''), 0, 120),
								name    => ($r->{'name'} // &coding_child_name(($r->{'task'} // ''), $where)),
								model   => ($r->{'model'} // $model),
								started => ($r->{'started'} // 0),
								ms      => ($r->{'ms'} // 0),
								state   => $failed ? 'failed' : 'done',
								said    => substr($said, 0, 160),
								ok      => $failed ? 0 : 1,
							};
							# Keep the live rows of the children still working; only this
							# slot becomes its finished summary.
							my $cur = ref $state->{'current'} eq 'HASH' ? $state->{'current'} : {};
							my %kids;
							foreach my $k ( ref $cur->{'children'} eq 'ARRAY' ? @{ $cur->{'children'} } : () ) {
								next unless ref $k eq 'HASH' && defined $k->{'slot'};
								$kids{ $k->{'slot'} } = $k;
							}
							$kids{$where} = $progress[$where];
							my @kids = map { $kids{$_} } sort { $a <=> $b } keys %kids;
							$state->{'current'} = {
								state    => 'subagents',
								total    => $batch_total,
								done     => scalar(grep { defined } @progress),
								children => [ @kids ],
								at       => &subs::rightNow(),
							};
							$state->{'updated'} = &subs::rightNow();
							&coding_run_state_save($id, $state);
							&coding_run_push($id, $conversation, $state);
						},
					});
					push @children, @{ $batch->{'records'} };
					$stop_after = $batch->{'stopped'} if length $batch->{'stopped'};
				}
				push @children, &coding_child_refused($_, "this run has already used its $child_max subagents") foreach @over;
				push @children, &coding_child_refused({ task => '' }, "$extra more tasks were not attempted") if $extra;
				$obs = join("\n", map { &coding_child_line($_) } @children);
				$obs = 'no task to run' unless length $obs;
				# A subagent's writes are the parent's to commit, and its model
				# time joins the run's so tok/s counts the whole run's work.
				foreach my $r ( @children ) {
					$state->{'model_ms'} = ($state->{'model_ms'} || 0) + ($r->{'model_ms'} // 0);
					foreach my $f ( ref $r->{'touched'} eq 'ARRAY' ? @{ $r->{'touched'} } : () ) { $touched{$f} = 1; }
				}
			}
			elsif (defined $action->{'actions'}) {
				# Independent actions in one reply: run them here, in order, in
				# this turn, and hand the answers back together. Validation is
				# all-or-nothing before anything runs (an unbatchable verb
				# refuses the whole batch), and a refused item after writes
				# rolls those writes back from the pre-batch snapshot.
				my ($batch_list, $batch_err) = &coding_batch_validate($action, 0, \%located_name, $access);
				if (defined $batch_err) {
					$obs = 'refused: ' . $batch_err;
				}
				else {
					my @items;
					my $batch_stop = '';
					my $batch_backup = &coding_batch_snapshot($batch_list);
					my %touched_before = %touched;
					foreach my $batch_idx (0 .. $#{$batch_list}) {
						my $sub = $batch_list->[$batch_idx];
						my $item_t0 = Time::HiRes::time();
						my $sobs;
						if (length $batch_stop) {
							$sobs = 'refused: not run - an earlier command in this batch stopped (' . $batch_stop . ')';
						}
						elsif (($sub->{'action'} // '') eq 'terminal' && $access eq 'guard') {
							# Batched commands go through the same staging a lone
							# terminal action does: destructive ones wait for a yes
							# unless the thread auto-approves, then run confirmed.
							my $bwhy = &subs::coding_terminal_destructive($sub->{'command'} // '');
							if (length $bwhy && &coding_conversation_auto_approve($conversation)) {
								$sobs = &Manager::coding_execute(undef, $sub, \%touched, { access => $access, run => $id, confirmed => 1, ping => $ping_run, privacy_scope => $privacy_scope });
							}
							elsif (length $bwhy) {
								$staged_turn{ $tries - 1 } = 1;
								my $bverdict = &coding_await_terminal($id, $conversation, $sub, $bwhy, undef, $ping_run);
								if ($bverdict eq 'approved') {
									$sobs = &Manager::coding_execute(undef, $sub, \%touched, { access => $access, run => $id, confirmed => 1, ping => $ping_run, privacy_scope => $privacy_scope });
								}
								elsif ($bverdict eq 'rejected') {
									$sobs = 'refused: the person declined that command, so nothing ran.';
								}
								else {
									$sobs = 'refused: the staged command stopped (' . $bverdict . ')';
									$batch_stop = $bverdict;
								}
							}
							else {
								$sobs = &Manager::coding_execute(undef, $sub, \%touched, { access => $access, run => $id, confirmed => $terminal_confirmed, ping => $ping_run, privacy_scope => $privacy_scope });
							}
						}
						else {
							$sobs = &Manager::coding_execute(undef, $sub, \%touched, { access => $access, run => $id, confirmed => $terminal_confirmed, ping => $ping_run, privacy_scope => $privacy_scope });
							if (($sub->{'action'} // '') eq 'run' && defined $sobs && $sobs =~ /^refused:/) {
								$sobs = &subs::coding_tool_run_refusal($sobs);
								$refused_step_verb = 'run';
								$batch_stop = 'run refused twice' if &coding_tool_gate_record(\%refused_verb, 'run');
							}
							if ((($sub->{'action'} // '') eq 'write' || ($sub->{'action'} // '') eq 'patch')
								&& defined $sobs && $sobs =~ /^refused:/) {
								$batch_stop = 'a write was refused';
							}
						}
						my $item_ms = int((Time::HiRes::time() - $item_t0) * 1000);
						push @items, { action => $sub, obs => (defined $sobs ? $sobs : '') };
						# Labelled like the combined answer the model sees, so the
						# stored step itself shows it rode in a batch - unlabelled,
						# batch items persisted as ordinary single steps and the
						# batching read as not taken. Each item keeps its own time.
						push @batch_steps, { action => $sub, observation => '[' . ($batch_idx + 1) . '/' . scalar(@{$batch_list}) . '] ' . &coding_batch_label($sub) . "\n" . &coding_step_view($sobs), ms => $item_ms };
					}
					$obs = &coding_batch_combine(\@items);
					if ((length $batch_stop
						|| grep { (($_->{'action'}->{'action'} // '') =~ /^(?:write|patch|run|terminal|test)$/
							&& (($_->{'obs'} // '') =~ /^refused:/)) } @items)
						&& scalar keys %{$batch_backup}) {
						my $rolled = &coding_batch_rollback($batch_backup);
						%touched = %touched_before;
						$obs .= "\n[batch rolled back: $rolled file(s) restored - nothing from this batch was kept]";
					}
					$batch_seen = 1 if @{$batch_list} >= 2;
					foreach my $sub (@{$batch_list}) {
						my $verb = $sub->{'action'} // '';
						if ($verb eq 'locate') {
							my $name = $sub->{'name'} // '';
							$located_name{$name} = 1 if length $name;
							$lookup_state{'seen'} = 1;
						}
						elsif ($verb eq 'semantic') {
							$lookup_state{'seen'} = 1;
						}
					}
				}
			}
			else {
				my $verb = $action->{'action'} // '';
				# A terminal command that could destroy something is staged: the
				# person sees the exact command (masked where it carries a secret)
				# and the reason, and it runs only on their yes. A benign command
				# runs at once. Sandbox never reaches the executor: the prompt does
				# not list terminal there, and the executor refuses it.
				my $staged_stop = '';
				if ($verb eq 'terminal' && $access eq 'guard') {
					my $why = &subs::coding_terminal_destructive($action->{'command'} // '');
					if (length $why && &coding_conversation_auto_approve($conversation)) {
						$terminal_confirmed = 1;
					}
					elsif (length $why) {
						$staged_turn{ $tries - 1 } = 1;
						my $verdict = &coding_await_terminal($id, $conversation, $action, $why, undef, $ping_run);
						if ($verdict eq 'approved') { $terminal_confirmed = 1; }
						elsif ($verdict eq 'rejected') {
							$obs = 'refused: the person declined that command, so nothing ran. Say what you meant to do and ask, or choose a command that only reads.';
						}
						else { $staged_stop = $verdict; }
					}
				}
				if (length $staged_stop) {
					if ($staged_stop eq 'cancelled') { $final = 'Stopped at your request.'; }
					else {
						$error = $staged_stop eq 'timeout'
							? 'the staged command waited more than 30 minutes for a yes'
							: 'the master that owns this worker is gone';
					}
					last;
				}
				if (!defined $obs) {
				my $lbounce = &coding_locate_bounce($action, \%lookup_state, \%located_name, $access);
				my $bounce = length $lbounce ? '' : &coding_batch_bounce($action, 0, $batch_bounced, $batch_seen);
				if (length $lbounce) {
					$obs = $lbounce;
				}
				elsif (length $bounce) {
					$batch_bounced = 1;
					$obs = $bounce;
				}
				# A commit that follows a review uses the same touched set: the
				# diff a person approved is the one the commit stages.
				elsif (($action->{'action'} // '') eq 'commit' && &coding_review_setting()
					&& !&coding_conversation_auto_approve($conversation)) {
					my @files = &coding_review_files(\%touched);
					$staged_turn{ $tries - 1 } = 1;
					my $verdict = &coding_await_commit($id, $conversation, \@files, undef, $ping_run);
					if ($verdict eq 'rejected') {
						$final = 'Stopped: the commit was rejected. The changed files are still in the tree.';
						last;
					}
					if ($verdict eq 'cancelled') {
						$final = 'Stopped at your request.';
						last;
					}
					if ($verdict eq 'timeout' || $verdict eq 'orphaned') {
						$error = $verdict eq 'timeout'
							? 'the commit waited more than 30 minutes for review'
							: 'the master that owns this worker is gone';
						last;
					}
					# Nothing was shown, or the tree moved under it: fail closed.
					if ($verdict eq 'diff_failed' || $verdict eq 'changed') {
						$error = $verdict eq 'changed'
							? 'the change moved after it was shown, so nothing was committed'
							: 'the change could not be shown for review, so nothing was committed';
						last;
					}
				}
				if (!length $lbounce && !length $bounce) {
					if ($verb eq 'locate') {
						my $name = $action->{'name'} // '';
						$located_name{$name} = 1 if length $name;
						$lookup_state{'seen'} = 1;
					}
					elsif ($verb eq 'semantic') {
						$lookup_state{'seen'} = 1;
					}
					$obs = &Manager::coding_execute(undef, $action, \%touched,
						{ access => $access, run => $id, confirmed => $terminal_confirmed, ping => $ping_run, privacy_scope => $privacy_scope });
					# A run command that missed its whitelist is the same loop
					# in another shape: harden it and count it like any other
					# refused tool. The second one ends the run.
					if ($verb eq 'run' && defined $obs && $obs =~ /^refused:/) {
						$obs = &subs::coding_tool_run_refusal($obs);
						$refused_step_verb = 'run';
						$stopped_verb = 'run' if &subs::coding_tool_gate_record(\%refused_verb, 'run');
						$state->{'refused_tools'} = { %refused_verb };
						$state->{'updated'} = &subs::rightNow();
					}
				}
				}
			}
			# Unread high-priority or emergency claim-board notes ride on this
			# turn's observation, so the next model call sees them once each.
			if (length $claim_common) {
				my $claim_note = eval { &coding_claim_messages_note($claim_common, $claim_agent, $claim_cache) } // '';
				$obs = (defined $obs ? $obs : '') . $claim_note if length $claim_note;
			}
			my $tool_ms = int((Time::HiRes::time() - $tool_t0) * 1000);
			# One step per batch item and per child, so a batch reads as the
			# parallel work it was; the reasoning belongs to the turn, so only
			# its first step carries it. Each step keeps how long its tool took,
			# which the frame shows at its foot.
			if (@batch_steps) {
				my $first = 1;
				foreach my $s (@batch_steps) {
					$s->{'reasoning'} = &coding_reasoning_view($reasoning) if $first && length $reasoning;
					$first = 0;
					push @steps, $s;
				}
			}
			elsif (scalar @children > 1) {
				my $first = 1;
				foreach my $r ( @children ) {
					my $s = { action => $action, observation => &coding_step_view(&coding_child_line($r)), subagent => $r };
					$s->{'reasoning'} = &coding_reasoning_view($reasoning) if $first && length $reasoning;
					$s->{'ms'} = ($r->{'ms'} // $tool_ms) + 0;
					$first = 0;
					push @steps, $s;
				}
			}
			else {
				my $step = { action => $action, observation => &coding_step_view($obs) };
				$step->{'ms'} = $tool_ms;
				# A refused tool is in the record with the verb, so a run that
				# kept asking for a tool it was not offered can be read back.
				$step->{'refused_tool'} = $refused_step_verb if length $refused_step_verb;
				# The audit record: which mode ran it, where, the command as it
				# ran (masked where it carries a secret), and whether a person
				# said yes before it ran.
				if (($action->{'action'} // '') eq 'terminal') {
					$step->{'terminal'} = {
						mode      => $access,
						host      => (defined $action->{'host'} && "$action->{'host'}" =~ /\S/ ? "$action->{'host'}" : 'local'),
						command   => &subs::coding_terminal_redact($action->{'command'} // ''),
						confirmed => $terminal_confirmed ? 1 : 0,
					};
				}
				$step->{'reasoning'} = &coding_reasoning_view($reasoning) if length $reasoning;
				$step->{'subagent'} = $children[0] if ref $children[0] eq 'HASH';
				$step->{'ms'} = ($children[0]{'ms'} // $tool_ms) + 0 if ref $children[0] eq 'HASH';
				push @steps, $step;
			}
			# The survey streak: a progress turn resets it, a read-only turn
			# advances it, and a refused turn or a check (run/test/a non-read
			# terminal) leaves it alone — none of those looked any further.
			my $refused_turn = ($gated || length $survey_refused
				|| (defined $obs && $obs =~ /^refused:/)) ? 1 : 0;
			$read_streak = &coding_survey_streak($read_streak, $action, $refused_turn, $obs);
			push @lines, 'ACTION: ' . encode_json($action);
			push @lines, 'OBSERVATION: ' . (defined $obs ? $obs : '');
			# Carry one line of the reasoning forward: it is the plan the
			# action came from, and without it the next turn re-derives the
			# task from ACTION/OBSERVATION lines alone.
			my $digest = &coding_reasoning_digest($reasoning);
			push @lines, 'NOTE: ' . $digest if length $digest;
			$last_action = $action;
			# A branch leaves the worktree through the queue, so the run records
			# the attempt: the panel then tells "queued" from "committed and
			# forgotten", which used to look identical.
			if (($action->{'action'} // '') eq 'run'
				&& ($action->{'command'} // '') =~ m{\bland_enqueue\.pl\b}) {
				my $said = &coding_step_view($obs);
				$state->{'land'} = {
					at      => &subs::rightNow(),
					command => substr($action->{'command'} // '', 0, 300),
					ok      => ($said =~ /^(?:refused|usage)/i || $said =~ /refused:/i) ? 0 : 1,
					said    => substr($said, 0, 400),
				};
			}
			$state->{'steps'} = \@steps;
			delete $state->{'current'};
			# A Stop pressed during this turn is a fact about the run, not a stale
			# field of this copy: carry it forward, or the save below erases it.
			$state->{'cancel'} = 1 if &coding_run_cancel_requested($id);
			$state->{'updated'} = &subs::rightNow();
			&coding_run_state_save($id, $state);
			&coding_run_push($id, $conversation, $state);
			# Two survey refusals in a row end the run instead of a third
			# identical refusal: the model is not going to write with what it
			# has, and each refusal still costs a full model call. The
			# handoff appended to the final answer carries what was read.
			if (defined $obs && $obs =~ /^refused: the survey budget is spent/) {
				$survey_refusals++;
			}
			else {
				$survey_refusals = 0;
			}
			if ($survey_refusals >= 2) {
				$state->{'stop_reason'} = 'survey budget: reads refused twice';
				$state->{'updated'} = &subs::rightNow();
				&coding_run_state_save($id, $state);
				&coding_run_push($id, $conversation, $state);
				$final = 'I stopped: the survey budget is spent and reads are refused, so I cannot look further this run; what was read so far is in the handoff below.';
				last;
			}
			# The same off-limits tool asked for twice ends the run: the stop
			# is recorded on the run and the answer says what it cannot do,
			# instead of the loop asking a third time.
			if (length $stopped_verb) {
				$state->{'stop_reason'} = 'refused twice: ' . $stopped_verb;
				$state->{'refused_tools'} = { %refused_verb };
				$state->{'updated'} = &subs::rightNow();
				&coding_run_state_save($id, $state);
				&coding_run_push($id, $conversation, $state);
				$final = &subs::coding_tool_stop_text($stopped_verb);
				last;
			}
			if ($stop_after eq 'cancelled') { $final = 'Stopped at your request.'; last; }
			if ($stop_after eq 'orphaned') { $error = 'the master that owns this worker is gone'; last; }
			if (($action->{'action'} || '') eq 'done' || ($action->{'action'} || '') eq 'say') {
				$final = $action->{'text'} // '';
				last;
			}
			# A tool that ran another model (a subagent, the vision role, an
			# embedding query) has left the cached context holding that call, not
			# this run's prefix. Re-warm the run's prefix now so the next turn
			# starts from it again.
			if (&subs::coding_action_evicts_cache($action)) {
				my $evwhy = ref $action->{'actions'} eq 'ARRAY' ? 'after tool batch'
					: 'after ' . ($action->{'action'} // 'tool');
				$ping_run->($evwhy, 1);
			}
		}
		# Hand the next run in this thread the window this pass ended with. It is
		# the last request's history (the final answer is appended to the thread
		# below, so it is not in this text) plus the thread count it already
		# carries. A run that never called the model leaves the previous window
		# in place; a compaction, a forget, or a thread that shrank past the
		# cursor makes the reader ignore it.
		if (length $history_sent) {
			eval { &subs::agent_store_window_save($conversation, $history_sent, $window_turns, $id, $history_thinking, $history_lines, $semantic_hint) };
		}
		# A run that used its whole budget without a final answer is not a
		# success: say so, or the panel would show the last step as if the work
		# had finished cleanly.
		if (!length $final && !length $error && $tries > $turn_max) {
			$error = "the run used its $turn_max-turn budget without finishing; the worktree may hold a partial change";
		}
		# The transcript is the next turn's memory, so it must not say "done"
		# for a run that failed. Put the reason in the record instead. The ask is
		# already saved above, so only the answer is appended here.
		my $said = length $final ? $final
			: (length $error ? 'The run failed: ' . $error : 'done');
		# An incomplete run's answer is the next run's memory, and a bare
		# "budget spent" teaches it nothing: append what was read and written
		# so an extension resumes instead of re-surveying the same files.
		my $incomplete = length $error
			|| $said =~ /survey budget|budget is spent|could not|can(?:not|'t)|have not|not (?:yet )?(?:finished|finish|fixed|complete)|stopped/i;
		if ($incomplete) {
			my $handoff = eval {
				&coding_run_handoff($state->{'steps'},
					length $error ? $error : substr($said, 0, 160));
			} // '';
			$said .= "\n\n" . $handoff if length $handoff;
		}
		push @{$remembered}, { role => 'assistant', content => $said, run_id => $id };
		&Manager::coding_conversation_save($conversation, $remembered);
		my $noted = &Manager::agent_registry_note('coding', $conversation, $remembered);
		$state->{'title'} = $noted->{'title'} || '' if ref $noted eq 'HASH';
		1;
	};
	if ($@) {
		$error = $@;
		$error =~ s/\s+$//;
	}
	# The worktree was this run's alone. The next job gets its own fork, but clear
	# the override so nothing here is mistaken for a repo root afterwards.
	my $worktree = $subs::coding_repo_override;
	$subs::coding_repo_override = undef;
	# What the run leaves behind. A branch with commits the trunk does not have
	# is work nobody queued: record it beside the run, so a settled panel can
	# say so instead of looking finished.
	if (defined $worktree && length $worktree && -d $worktree) {
		my ($ahead) = $coding_git_run->('git', '-C', $worktree, 'rev-list', '--count', 'origin/working..HEAD');
		$ahead = '' unless defined $ahead;
		$ahead =~ s/\s+//g;
		$ahead = 0 unless $ahead =~ /^\d+$/;
		$state->{'worktree'} = $worktree;
		$state->{'land_pending'} = $ahead + 0;
	}
	# A finished or failed run has nothing in flight; the panel must not keep
	# showing the last step as still acting, nor a commit still waiting.
	delete $state->{'current'};
	delete $state->{'pending_commit'};
	$state->{'final'} = $final;
	$state->{'error'} = $error if length $error;
	$state->{'version'} = &subs::jawn_version();
	$state->{'state'} = length $error ? 'failed' : 'finished';
	# A note that asked for this work is completed only when the run finished
	# cleanly; a failed or stopped run leaves it open so the nightly can try again.
	if (!length $error && !$state->{'cancel'} && length $note_uuid) {
		$state->{'note_completed'} = eval { &subs::notes_status_set($note_uuid, 'completed') } ? 1 : 0;
	}
	$state->{'finished'} = &subs::rightNow();
	$state->{'updated'} = &subs::rightNow();
	&coding_run_state_save($id, $state);
	&coding_run_push($id, $conversation, $state);
	# A Pen handoff gets its answer back in the room it was asked from. After
	# the run record is durable, so a Pen failure can never cost the run; the
	# helper is a no-op for every conversation that is not a handoff.
	eval { &coding_pen_reply($id, $state) };
	# The run is over; its Stop row has no more work to do.
	&subs::setting_setter({
		app     => '__president',
		setting => 'coding_cancel_' . $id,
		value   => '',
	});
	# A finished, failed or stopped run is the moment the work can be read as a
	# feeling. It is off unless the person turned the source on, and it never reads
	# the code: only the person's follow-up words, the outcome and the run history.
	# Guarded: a mood failure must never take the worker down after its work is
	# done.
	eval {
		require JawnOS::Domain::Feel unless defined &subs::health_coding_feel;
		# The transcript was just saved, so reload it here rather than reach into
		# the loop's own scope; the person's follow-up turns are the tone.
		my $thread = eval { &Manager::coding_conversation_load($conversation) };
		$thread = [] unless ref $thread eq 'ARRAY';
		&subs::health_coding_feel({
			conversation => $conversation,
			task => $task,
			messages => $thread,
			ok => (length $error ? 0 : 1),
			failed => (length $error ? 1 : 0),
			cancelled => ($state->{'cancel'} ? 1 : 0),
			model_read => 1,
			now => &subs::rightNow(),
		});
	};
	if (length $error) { $job->fail($error); return }
	$job->finish({ conversation => $conversation, version => $state->{'version'} });
	return;
}

1;
