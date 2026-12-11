#!/usr/bin/perl

# Benchmark the house's embedding models on a symbol-level code corpus.
#
#   perl qa/code-index/bench.pl [--root DIR] [--limit N] MODEL
#   perl qa/code-index/bench.pl [--root DIR] --merged [--limit N] MODEL
#
# One MODEL per run: it warms the model, builds a symbol-level index over a
# fixed set of coding files, reports build seconds / chunks per second /
# dimension, then scores a small gold query set at top-1/3/5.
#
# --merged answers "does adding the code docs slow the Guide index?": it builds
# the Guide catalogue alone, then the Guide docs and the code chunks in one doc
# set, and reports the wall time and file size of each.
#
# It reads the live settings (ollama_embed_url; on dev that is the local
# daemon) and writes only /tmp/bench-*.json. --root lets it run against the
# primary checkout while the script itself lives in a worktree.

use strict;
use warnings;
use utf8;

use FindBin;
use Cwd ();
use File::Slurp qw(read_file);
use JSON::PP ();

my @args = @ARGV;
my $root = Cwd::abs_path("$FindBin::Bin/../..") || "$FindBin::Bin/../..";
my $merged = 0;
my $limit = 0;
my @rest;
while (@args) {
	my $a = shift @args;
	if ($a eq '--root') { $root = shift @args; next; }
	if ($a eq '--merged') { $merged = 1; next; }
	if ($a eq '--limit') { $limit = shift @args; next; }
	push @rest, $a;
}
my $model = $rest[0] // 'nomic-embed-text';

chdir $root or die "bench: cannot chdir to $root: $!\n";
unshift @INC, "$root/lib";
require JawnOS;

my $app = JawnOS->new;

# The corpus: the coding agent's own surface, so a query can be judged against
# a real symbol rather than a help topic.
my @files = qw(
	lib/JawnOS/Domain/Coding.pm
	lib/JawnOS/Domain/AgentHost.pm
	lib/JawnOS/Domain/Ai2.pm
	lib/JawnOS/Domain/Device2.pm
	lib/JawnOS/Domain/Semantic.pm
	lib/JawnOS/Manager/Part29.pm
	perl/crew.pl
	perl/help.pl
	public/js/manager/thejawn_companion.js
	public/js/manager/coding.js
);

# One chunk per top-level sub/function: header, its doc comment, its body. The
# body ends at the next line whose first character is "}", which is how this
# tree formats top-level declarations. A one-line declaration is its own chunk.
sub chunks_for {
	my ($path) = @_;
	my $text = eval { read_file($path) } // '';
	return () unless length $text;
	my @lines = split /\n/, $text, -1;
	my @out;
	my $i = 0;
	while ($i < @lines) {
		my $line = $lines[$i];
		my ($name, $kind);
		if ($path =~ /\.(?:pm|pl)$/ && $line =~ /^\s*sub\s+([A-Za-z_]\w*)/) {
			($name, $kind) = ($1, 'sub');
		}
		elsif ($path =~ /\.js$/ && $line =~ /^\s*(?:async\s+)?function\s+([A-Za-z_\$][\w\$]*)\s*\(/) {
			($name, $kind) = ($1, 'function');
		}
		unless (defined $name) { $i++; next; }
		my @doc;
		my $d = $i - 1;
		while ($d >= 0 && $lines[$d] =~ /^\s*(?:#|\/\/|\*|\/\*)/) {
			unshift @doc, $lines[$d];
			$d--;
		}
		my $open = () = $line =~ /\{/g;
		my $close = () = $line =~ /\}/g;
		my $end = $i;
		if (!$open || $open != $close) {
			my $j = $i + 1;
			while ($j < @lines) {
				if ($lines[$j] =~ /^\}/) { $end = $j; last; }
				$j++;
			}
			$end = $j if $j < @lines;
		}
		my $body = join "\n", @lines[$i .. $end];
		my $chunk = join "\n",
			("$path:" . ($i + 1) . '-' . ($end + 1) . " $kind $name"), @doc, $body;
		$chunk = substr($chunk, 0, 4000);
		push @out, {
			id    => "$path#$name",
			title => $name,
			text  => $chunk,
			path  => $path,
			name  => $name,
			start => $i + 1,
			end   => $end + 1,
		};
		$i = $end + 1;
	}
	return @out;
}

my @chunks;
push @chunks, chunks_for($_) for @files;
die "bench: no chunks (is --root the repo?)\n" unless @chunks;

# A small gold set: a natural sentence a person might type, and the symbol it
# should reach. Symbols that the corpus did not capture are reported, not
# silently counted.
my @gold = (
	[ 'queue a coding run for a conversation', 'coding_run_enqueue' ],
	[ 'the number of model turns one coding run gets', 'coding_run_turn_max' ],
	[ 'save a run snapshot for the panel', 'coding_run_state_save' ],
	[ 'run several subagents at the same time', 'coding_run_subagents' ],
	[ 'how many turns a child subagent may take', 'coding_child_max_setting' ],
	[ 'which machine a coding conversation runs on', 'agent_host_resolve' ],
	[ 'the rows for the agent host picker', 'agent_host_rows' ],
	[ 'the default nightly coding host', 'agent_host_default' ],
	[ 'find the peer row for a device name', 'peer_machine_row' ],
	[ 'resolve a stored model against what this host can reach', 'resolve_model' ],
	[ 'choose a viable model for a role', 'choose_model' ],
	[ 'the coding agent system prompt', 'coding_prompt' ],
	[ 'handle one coding agent action', 'coding_execute' ],
	[ 'the chat call that forwards to a peer Ollama', 'ai_chat_raw' ],
	[ 'build the semantic index', 'semantic_build' ],
	[ 'query the semantic index', 'semantic_query' ],
	[ 'where the desktop companion is restored', 'thejawnCompanionRestore' ],
	[ 'the companion home spot', 'thejawnCompanionHomeTarget' ],
	[ 'the panel polls a coding run', 'codingChatPoll' ],
);

# A fixed sample for speed, but keep every gold target whatever its position.
if ($limit && @chunks > $limit) {
	my %gold_names = map { $_->[1] => 1 } @gold;
	my @keep = @chunks[0 .. $limit - 1];
	my %have = map { $_->{'id'} => 1 } @keep;
	push @keep, grep { !$have{ $_->{'id'} } && $gold_names{ $_->{'name'} } } @chunks;
	@chunks = @keep;
}
my %by_name;
push @{ $by_name{ $_->{'name'} } }, $_->{'id'} for @chunks;
my @gold_live = grep { $by_name{ $_->[1] } } @gold;
my @missing = map { $_->[1] } grep { !$by_name{ $_->[1] } } @gold;

my $json = JSON::PP->new->canonical;

if ($merged) {
	my $guide_docs = eval { subs::semantic_documents() } || [];
	my @guide = ref $guide_docs eq 'ARRAY' ? @{$guide_docs} : ();
	unless (@guide) {
		print $json->encode({ model => $model, mode => 'merged', ok => 0,
			error => 'the Guide catalogue could not be read' }), "\n";
		exit 0;
	}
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
		documents => [ @guide, @chunks ], backend => 'ollama', model => $model,
		path => '/tmp/bench-merged.json', batch => 32, request_timeout => 300,
	});
	my $merged_secs = time - $t0;
	my @gs = stat('/tmp/bench-guide.json');
	my @ms = stat('/tmp/bench-merged.json');
	print $json->encode({
		model => $model, mode => 'merged', guide_docs => scalar @guide,
		code_docs => scalar @chunks,
		guide_ok => ($a->{'ok'} ? 1 : 0), guide_secs => $guide_secs,
		guide_bytes => ($gs[7] // 0), guide_error => ($a->{'error'} // ''),
		merged_ok => ($b->{'ok'} ? 1 : 0), merged_secs => $merged_secs,
		merged_bytes => ($ms[7] // 0), merged_error => ($b->{'error'} // ''),
	}), "\n";
	exit 0;
}

# A cold-load is not the model's speed: warm it once, then time the build.
my $warm = eval { subs::ai_embedding_texts(['warmup'], $model, { request_timeout => 120, batch => 1 }) };
unless (ref $warm eq 'HASH' && $warm->{'ok'}) {
	print $json->encode({ model => $model, ok => 0,
		error => 'warmup: ' . (ref $warm eq 'HASH' ? ($warm->{'error'} // 'failed') : 'failed') }), "\n";
	exit 0;
}

my $slug = $model;
$slug =~ s/[^A-Za-z0-9]+/_/g;
my $path = "/tmp/bench-$slug.json";
my $t0 = time;
my $r = subs::semantic_build({
	documents => \@chunks, backend => 'ollama', model => $model,
	path => $path, batch => 32, request_timeout => 300,
});
my $secs = time - $t0;
unless (ref $r eq 'HASH' && $r->{'ok'}) {
	print $json->encode({ model => $model, ok => 0,
		error => (ref $r eq 'HASH' ? ($r->{'error'} // 'build failed') : 'build failed'),
		secs => $secs }), "\n";
	exit 0;
}
my $index = subs::semantic_load($path);
my ($top1, $top3, $top5) = (0, 0, 0);
my @details;
foreach my $g (@gold_live) {
	my ($query, $sym) = @{$g};
	my $expect = $by_name{$sym}[0];
	my $q = subs::semantic_query($query, { index => $index, limit => 5 });
	my @ids = map { $_->{'id'} } @{ $q->{'matches'} // [] };
	my $rank = 0;
	for my $k (0 .. $#ids) { if ($ids[$k] eq $expect) { $rank = $k + 1; last; } }
	$top1++ if $rank == 1;
	$top3++ if $rank && $rank <= 3;
	$top5++ if $rank && $rank <= 5;
	push @details, { query => $query, expect => $sym, rank => $rank, got => \@ids };
}
print $json->encode({
	model => $model, ok => 1, dim => ($r->{'dim'} // 0),
	chunks => scalar @chunks, secs => $secs,
	chunks_per_sec => ($secs > 0 ? sprintf('%.2f', scalar(@chunks) / $secs) : 0),
	bytes => (-s $path // 0), queries => scalar @gold_live,
	missing => \@missing, top1 => $top1, top3 => $top3, top5 => $top5,
	details => \@details,
}), "\n";
