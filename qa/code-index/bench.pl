#!/usr/bin/perl

# Benchmark the house's embedder on the Coding agent's code index.
#
#   perl qa/code-index/bench.pl [--root DIR] [--paths a,b] [--limit N] [--model] MODEL
#   perl qa/code-index/bench.pl [--root DIR] --merged [--limit N] MODEL
#
# This runs the SHIPPED path, not a copy of it: subs::code_index_chunks ->
# subs::code_index_build -> subs::code_index_query, the same chunker, SQLite
# schema and cosine the Coding agent uses (lib/JawnOS/Domain/CodeIndex.pm). One
# MODEL per run: it warms the model, builds an index over the coding surface
# into a temp database, then scores a gold set at top-1/3/5.
#
# The corpus defaults to the coding surface (@CODE_INDEX_DEFAULT); --paths
# samples a subtree or a file list. --limit caps the corpus by whole files,
# always keeping any file that holds a gold target, so a small run still scores
# every query it can.
#
# --merged answers "does adding the code docs slow the Guide index?": it builds
# the Guide catalogue alone, then the Guide docs and the code chunks in one doc
# set, and reports the wall time and file size of each.
#
# It reads the live settings (ollama_embed_url; JAWNOS_OLLAMA_EMBED_URL
# overrides them) and writes only /tmp/bench-<slug>.db and /tmp/bench-*.json.
# It never writes run/code_index.db. --root lets it run against the primary
# checkout while the script itself lives in a worktree.

use strict;
use warnings;
use utf8;

use FindBin;
use Cwd ();
use JSON::PP ();

my @args = @ARGV;
my $root = Cwd::abs_path("$FindBin::Bin/../..") || "$FindBin::Bin/../..";
my $merged = 0;
my $limit = 0;
my @paths;
my @rest;
while (@args) {
	my $a = shift @args;
	if ($a eq '--root') { $root = shift @args; next; }
	if ($a eq '--merged') { $merged = 1; next; }
	if ($a eq '--limit') { $limit = shift @args; next; }
	if ($a eq '--paths') {
		my $v = shift @args;
		@paths = grep { length } split /,/, ($v // '');
		next;
	}
	if ($a eq '--model') { push @rest, shift @args; next; }
	push @rest, $a;
}
my $model = $rest[0] // 'granite-embedding:278m';

chdir $root or die "bench: cannot chdir to $root: $!\n";
unshift @INC, "$root/lib";
require JawnOS;

my $app = JawnOS->new;

# The gold set: a short phrase a person might type, and the long imperative task
# prose the production prompt actually sends. Each row is
# [query, expected symbol, group]. A symbol the corpus did not capture is
# reported as missing, never silently counted.
my @gold = (
	# --- short: a natural phrase, one symbol ---
	[ 'queue a coding run for a conversation', 'coding_run_enqueue', 'short' ],
	[ 'the number of model turns one coding run gets', 'coding_run_turn_max', 'short' ],
	[ 'save a run snapshot for the panel', 'coding_run_state_save', 'short' ],
	[ 'run several subagents at the same time', 'coding_run_subagents', 'short' ],
	[ 'how many turns a child subagent may take', 'coding_child_max_setting', 'short' ],
	[ 'which machine a coding conversation runs on', 'agent_host_resolve', 'short' ],
	[ 'the rows for the agent host picker', 'agent_host_rows', 'short' ],
	[ 'the default nightly coding host', 'agent_host_default', 'short' ],
	[ 'find the peer row for a device name', 'peer_machine_row', 'short' ],
	[ 'resolve a stored model against what this host can reach', 'resolve_model', 'short' ],
	[ 'choose a viable model for a role', 'choose_model', 'short' ],
	[ 'the coding agent system prompt', 'coding_prompt', 'short' ],
	[ 'handle one coding agent action', 'coding_execute', 'short' ],
	[ 'the chat call that forwards to a peer Ollama', 'ai_chat_raw', 'short' ],
	[ 'build the semantic index', 'semantic_build', 'short' ],
	[ 'query the semantic index', 'semantic_query', 'short' ],
	[ 'where the desktop companion is restored', 'thejawnCompanionRestore', 'short' ],
	[ 'the companion home spot', 'thejawnCompanionHomeTarget', 'short' ],
	[ 'the panel polls a coding run', 'codingChatPoll', 'short' ],

	# --- long: full task prose, the shape the Coding prompt sends ---
	[ "Add a Reset number 1 position row to the desktop Jawn's right-click menu, so a pinned spot can be cleared without dragging him. Add a test for it and update the help topic. Do not commit or land: stop when the tests pass and say done.", 'thejawnCompanionMenuShow', 'long' ],
	[ 'add a reset number 1 position row to the desktop companion right-click menu so a pinned spot can be cleared', 'thejawnCompanionMenuShow', 'long' ],
	[ 'Add a route that queues a coding run for a conversation and returns the new run id.', 'coding_run_enqueue', 'long' ],
	[ 'Change the maximum number of model turns one coding run may take, and make the panel read the same limit.', 'coding_run_turn_max', 'long' ],
	[ 'When a coding run is paused, save its snapshot so the panel can restore it after a reload.', 'coding_run_state_save', 'long' ],
	[ 'Allow several subagents to be spawned at the same time within one coding run.', 'coding_run_subagents', 'long' ],
	[ 'Decide which machine a coding conversation should run on before dispatching its subagents.', 'agent_host_resolve', 'long' ],
	[ 'Build the list of rows for the agent host picker on the coding panel.', 'agent_host_rows', 'long' ],
	[ 'Forward a raw chat call to a peer Ollama and return its response.', 'ai_chat_raw', 'long' ],
	[ 'Restore the desktop companion to his saved spot after a reload.', 'thejawnCompanionRestore', 'long' ],
	[ 'Read the companion home spot so he returns there when dismissed.', 'thejawnCompanionHomeTarget', 'long' ],
	[ 'Poll a coding run from the panel so its streamed output keeps arriving.', 'codingChatPoll', 'long' ],
);

# The corpus, from the shipped chunker.
my $all = subs::code_index_chunks($root, (@paths ? \@paths : undef));
die "bench: no chunks (is --root the repo?)\n" unless ref $all eq 'ARRAY' && @$all;

# --limit caps by whole files, keeping every gold target whatever its position.
my @build_paths;
my $indexed;
my $sampled = 0;
if ($limit && @$all > $limit) {
	$sampled = 1;
	my %gold_names = map { $_->[1] => 1 } @gold;
	my %keep_path;
	my $n = 0;
	for my $c (@$all) {
		$keep_path{ $c->{'path'} } = 1 if $n < $limit;
		$n++;
	}
	$keep_path{ $_->{'path'} } = 1 for grep { $gold_names{ $_->{'name'} } } @$all;
	@build_paths = sort keys %keep_path;
	$indexed = [ grep { $keep_path{ $_->{'path'} } } @$all ];
}
else {
	$indexed = $all;
	@build_paths = @paths;
}

my %by_name;
push @{ $by_name{ $_->{'name'} } }, $_->{'id'} for @$indexed;
my @gold_live = grep { $by_name{ $_->[1] } } @gold;
my @missing = map {
	{ query => $_->[0], expect => $_->[1], group => $_->[2] }
} grep { !$by_name{ $_->[1] } } @gold;

my $json = JSON::PP->new->canonical;

if ($merged) {
	my $guide_docs = eval { subs::semantic_documents() } || [];
	my @guide = ref $guide_docs eq 'ARRAY' ? @{$guide_docs} : ();
	unless (@guide) {
		print $json->encode({ model => $model, mode => 'merged', ok => 0,
			error => 'the Guide catalogue could not be read' }), "\n";
		exit 0;
	}
	# A semantic document takes its text (and its title) from the chunk.
	my @code_docs = map {
		{ id => $_->{'id'}, title => $_->{'name'}, kind => 'code', text => $_->{'text'} }
	} @$indexed;
	# Warm the model once so the Guide-alone timing is not a cold load.
	eval { subs::ai_embedding_texts(['warmup'], $model, { request_timeout => 120, batch => 1 }) };
	my $t0 = time;
	my $a = subs::semantic_build({
		documents => \@guide, backend => 'ollama', model => $model,
		path => '/tmp/bench-guide.json', batch => 32, request_timeout => 300,
	});
	my $guide_secs = time - $t0;
	$t0 = time;
	my $b = subs::semantic_build({
		documents => [ @guide, @code_docs ], backend => 'ollama', model => $model,
		path => '/tmp/bench-merged.json', batch => 32, request_timeout => 300,
	});
	my $merged_secs = time - $t0;
	my @gs = stat('/tmp/bench-guide.json');
	my @ms = stat('/tmp/bench-merged.json');
	print $json->encode({
		model => $model, mode => 'merged', guide_docs => scalar @guide,
		code_docs => scalar @code_docs,
		guide_ok => ($a->{'ok'} ? 1 : 0), guide_secs => $guide_secs,
		guide_bytes => ($gs[7] // 0), guide_error => ($a->{'error'} // ''),
		merged_ok => ($b->{'ok'} ? 1 : 0), merged_secs => $merged_secs,
		merged_bytes => ($ms[7] // 0), merged_error => ($b->{'error'} // ''),
	}), "\n";
	exit 0;
}

# A cold load is not the model's speed: warm it once, then time the build.
my $warm = eval { subs::ai_embedding_texts(['warmup'], $model, { request_timeout => 120, batch => 1 }) };
unless (ref $warm eq 'HASH' && $warm->{'ok'}) {
	print $json->encode({ model => $model, ok => 0,
		error => 'warmup: ' . (ref $warm eq 'HASH' ? ($warm->{'error'} // 'failed') : 'failed') }), "\n";
	exit 0;
}

my $slug = $model;
$slug =~ s/[^A-Za-z0-9]+/_/g;
my $tmpdb = "/tmp/bench-$slug.db";
unlink $tmpdb, "$tmpdb-wal", "$tmpdb-shm";

my $t0 = time;
my $r = subs::code_index_build({
	repo    => $root,
	path    => $tmpdb,
	model   => $model,
	(@build_paths ? (paths => \@build_paths) : ()),
	batch => 32, request_timeout => 300,
});
my $secs = time - $t0;
unless (ref $r eq 'HASH' && $r->{'ok'}) {
	print $json->encode({ model => $model, ok => 0,
		error => (ref $r eq 'HASH' ? ($r->{'error'} // 'build failed') : 'build failed'),
		path => $tmpdb, secs => $secs }), "\n";
	exit 0;
}

# Score the shipped query path. A rank of 0 means "not in the top 5"; the
# shipped query caps its own limit, so the bench never looks further.
my $QUERY_LIMIT = 5;
my %tally;
my @details;
foreach my $g (@gold_live) {
	my ($query, $sym, $group) = @{$g};
	my $q = subs::code_index_query($query, { path => $tmpdb, limit => $QUERY_LIMIT });
	my @matches = @{ (ref $q eq 'HASH' ? $q->{'matches'} : undef) // [] };
	my @names = map { $_->{'name'} } @matches;
	my $rank = 0;
	for my $k (0 .. $#matches) {
		if (($matches[$k]{'name'} // '') eq $sym) { $rank = $k + 1; last; }
	}
	my $t = $tally{$group} ||= { n => 0, top1 => 0, top3 => 0, top5 => 0 };
	$t->{'n'}++;
	$t->{'top1'}++ if $rank == 1;
	$t->{'top3'}++ if $rank && $rank <= 3;
	$t->{'top5'}++ if $rank && $rank <= 5;
	push @details, {
		query => $query, expect => $sym, group => $group,
		rank => $rank, found => ($rank ? 1 : 0),
		got => \@names,
		query_ok => (ref $q eq 'HASH' && $q->{'ok'} ? 1 : 0),
		error => (ref $q eq 'HASH' ? ($q->{'error'} // '') : 'query failed'),
	};
}

my $total = { n => 0, top1 => 0, top3 => 0, top5 => 0 };
foreach my $t (values %tally) {
	$total->{$_} += $t->{$_} for qw(n top1 top3 top5);
}
my $zero = { n => 0, top1 => 0, top3 => 0, top5 => 0 };

print $json->encode({
	model => $model, ok => 1,
	path => $tmpdb, dim => ($r->{'dim'} // 0),
	chunks => scalar @$indexed, embedded => ($r->{'embedded'} // 0),
	secs => $secs,
	chunks_per_sec => ($secs > 0 ? sprintf('%.2f', scalar(@$indexed) / $secs) : 0),
	bytes => (-s $tmpdb // 0),
	sampled => $sampled, limit => $limit,
	queries => scalar @gold_live,
	short => $tally{'short'} // $zero,
	long => $tally{'long'} // $zero,
	total => $total,
	missing => \@missing,
	details => \@details,
}), "\n";
