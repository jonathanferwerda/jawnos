#!/usr/bin/perl
# guide_learn_distill.pl - synthetic paraphrases for the Guide's action router
#
#   perl scripts/guide_learn_distill.pl [--dry-run] [--self-test]
#       [--n N] [--per-seed N] [--out PATH] [--model NAME] [--url URL]
#       [--out-limit N] [--live] [--db PATH] [--folds N] [--epochs N] [--dim N]
#       [--logistic-dim N] [--logistic-epochs N] [--seed N] [--json]
#       [--seed-calls] [--max-seeds N] [--max-seconds N] [--min-action-rows N]
#       [--chrono] [--holdout-frac F] [--help]
#
# Seeds are the sixty hand-written labelled turns of the benchmark fixture
# (scripts/guide_learn_bench.pl, guide_learn_fixture_rows), or the labelled
# successes of guide_turn when --live is passed (opened mode=ro). The closed
# vocabulary is the fixture's ten actions, or the ledger's own actions under
# --live; actions with fewer than --min-action-rows labelled turns (default 5)
# are dropped so a class cannot be trained or scored on a handful of rows. A
# local generative Ollama model is asked for paraphrases over that vocabulary;
# every reply is parsed and validated against it, junk is dropped, duplicates
# collapse, and the result is written in the fixture's row shape
# ({ question, topic, window_app, action }).
#
#   --dry-run   no model, no network: a deterministic template expander
#               (lead-ins, tails and synonym swaps) produces the synthetic
#               rows instead, then the comparison runs. The mode a test uses.
#   --self-test internal assertions over the expander, the validator, the
#               reply parser, the split and the comparison. No network.
#   --model     a local Ollama model name. Only a URL on 127.0.0.1/localhost
#               is accepted; there is no cloud or paid path and the configured
#               help_assistant model is never used. Without --model the first
#               installed model whose capabilities include completion is used;
#               if none is installed the run falls back to the template
#               expander and says so.
#   --live     read the ledger's labelled successes and use its own actions as
#               the closed vocabulary, so a live run can train and score every
#               class the person actually invokes.
#   --seed-calls
#               model mode asks once per seed (--per-seed paraphrases) instead
#               of once per action (--n), bounded by --max-seeds (120) and
#               --max-seconds (1200). The paraphrase prompt names the seed, so
#               the model varies that turn rather than the whole class.
#   --chrono   score a chronological split instead of grouped folds: the first
#               70% of the seeds train and the last 30% (--holdout-frac) are
#               the real held-out turns. This is the only honest split for a
#               live ledger, where the fixture's grouped folds assume balanced
#               hand-written classes.
#
# The comparison trains the production weighted-memory router (a local copy of
# guide_turn_action_hint), the hashed perceptron and the multinomial logistic
# regression from scripts/guide_learn_bench.pl on seed-only and seed+synthetic
# training sets, and scores them on held-out real turns (chronological) or the
# fixture's held-out hand-written slice (grouped), plus a synthetic slice
# (paraphrases of held-out seeds only, so no test paraphrase was trained on its
# own seed). Synthetic data can flatter itself; the real turns are the number
# that matters.
#
# Read-only: no database write, no setting, no Guide wiring. It writes only
# the corpus named by --out, and nothing when --out is absent.
use strict;
use warnings;

use FindBin;
use File::Basename qw(dirname);
use Cwd qw(abs_path);
use Getopt::Long qw(GetOptions);
use JSON::PP ();

my $ROOT = abs_path(dirname(abs_path(__FILE__)) . '/..');
require "$ROOT/scripts/guide_learn_bench.pl";

my $OLLAMA = 'http://127.0.0.1:11434';
my $DEFAULT_PER_SEED = 4;
my $DEFAULT_PER_ACTION = 12;

# ------------------------------------------------------------- vocabulary

# The closed vocabulary is exactly the actions the seed rows name: the
# fixture's ten by default, or the ledger's own set when live rows are passed.
# A synthetic row outside it can never be a training label for the router that
# is scored.
sub guide_distill_vocabulary {
	my ($rows) = @_;
	$rows = guide_learn_fixture_rows() unless ref $rows eq 'ARRAY';
	my %seen;
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		my $action = lc($row->{'action'} // '');
		$seen{$action} = 1 if length $action;
	}
	return [ sort keys %seen ];
}

# Count labelled rows per action, in first-seen order, so a live report can
# name what the ledger holds before the minimum filter drops a thin class.
sub guide_distill_action_counts {
	my ($rows) = @_;
	my (%count, @order);
	foreach my $row ( @{ $rows || [] } ) {
		next unless ref $row eq 'HASH';
		my $action = lc($row->{'action'} // '');
		next unless length $action;
		push @order, $action unless exists $count{$action};
		$count{$action}++;
	}
	return { map { $_ => $count{$_} } @order };
}

# Keep only rows whose action has at least $min labelled turns. A class with
# four rows cannot train a router or carry a held-out score, and letting it
# through turns a small ledger into a misleading macro-F1. Order is preserved
# (the live loader already sorts by timestamp), so a chronological split stays
# chronological.
sub guide_distill_filter_actions {
	my ($rows, $min) = @_;
	$min = 1 unless defined $min && $min > 0;
	my $counts = guide_distill_action_counts($rows);
	my @kept = grep {
		ref $_ eq 'HASH'
			&& ($counts->{ lc($_->{'action'} // '') } // 0) >= $min
	} @{ $rows || [] };
	my @dropped = grep { ($counts->{$_} // 0) < $min } keys %{$counts};
	return (\@kept, $counts, [ sort @dropped ]);
}

sub guide_distill_vocab_hash {
	my ($actions) = @_;
	$actions = guide_distill_vocabulary() unless ref $actions eq 'ARRAY';
	return { map { $_ => 1 } @{$actions} };
}

# The topic and window app a synthetic row carries by default: the most common
# pair over the fixture seeds for that action, ties broken alphabetically, so
# the expander is deterministic. A blank value is a legitimate answer (the
# fixture has rows with no topic and rows with no app).
sub guide_distill_defaults {
	my ($seeds) = @_;
	my %count;
	foreach my $row ( @{ $seeds || [] } ) {
		next unless ref $row eq 'HASH' && length($row->{'action'} // '');
		my $key = ($row->{'topic'} // '') . "\x00" . ($row->{'window_app'} // '');
		$count{ $row->{'action'} }{'pair'}{$key}++;
	}
	my %out;
	foreach my $action ( keys %count ) {
		my @rank = sort {
			$count{$action}{'pair'}{$b} <=> $count{$action}{'pair'}{$a}
				|| $a cmp $b
		} keys %{ $count{$action}{'pair'} };
		my ($topic, $app) = split /\x00/, $rank[0], 2;
		$out{$action} = { topic => defined $topic ? $topic : '',
			window_app => defined $app ? $app : '' };
	}
	return \%out;
}

# ---------------------------------------------------------- row hygiene

# One comparison key for a question: case, punctuation and spacing folded. A
# paraphrase that only changes a comma is not a new training example.
sub guide_distill_question_key {
	my ($text) = @_;
	my $s = lc(defined $text ? "$text" : '');
	$s =~ s/[^a-z0-9\s]+/ /g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

# Accept a raw row from any source and return a fixture-shaped row, or undef.
# The question must be a non-empty string; the action must be in the closed
# vocabulary; topic and window_app degrade to '' rather than failing a row.
sub guide_distill_valid_row {
	my ($row, $vocab, $defaults) = @_;
	return undef unless ref $row eq 'HASH';
	my $question = $row->{'question'};
	return undef unless defined $question && !ref $question;
	$question =~ s/\s+/ /g;
	$question =~ s/^\s+|\s+$//g;
	return undef if length($question) < 3 || length($question) > 200;
	return undef unless $question =~ /[a-z]/i;
	return undef unless grep { length } split /\s+/, $question;
	my $action = lc($row->{'action'} // '');
	return undef unless length $action && $vocab->{$action};
	my $topic = defined $row->{'topic'} && !ref $row->{'topic'} ? "$row->{'topic'}" : '';
	my $app = defined $row->{'window_app'} && !ref $row->{'window_app'}
		? "$row->{'window_app'}" : '';
	$topic =~ s/^\s+|\s+$//g;
	$app =~ s/^\s+|\s+$//g;
	return {
		question => $question,
		topic => $topic,
		window_app => $app,
		action => $action,
	};
}

# Collapse exact (action, folded question) duplicates, first wins. The seed
# order is the fixture's round-robin order, so "first wins" is reproducible.
sub guide_distill_dedupe {
	my ($rows) = @_;
	my %seen;
	my @out;
	foreach my $row ( @{ $rows || [] } ) {
		my $key = guide_distill_question_key($row->{'question'});
		next unless length $key;
		my $id = $row->{'action'} . "\x00" . $key;
		next if $seen{$id}++;
		push @out, $row;
	}
	return \@out;
}

# ------------------------------------------------------ offline expander

# Deterministic lead-ins, tails and synonym swaps. Every expansion of a seed
# question keeps that seed's action, and its topic/window app by default; the
# expander is what makes --dry-run and --self-test work with no model.
# Lead-ins come in two families: a WH-question takes "can you tell me ...",
# an imperative ("open the gallery") takes "can you ..." instead. Mixing them
# yields "can you tell me open the gallery", so the first word decides.
sub guide_distill_is_imperative {
	my ($base) = @_;
	return $base =~ /\A(?:open|play|find|list|show|search|put|launch|locate|shuffle|get|give|make|remind|start|close)\b/;
}

sub guide_distill_leads {
	my ($imperative) = @_;
	return ( '', 'please ', 'hey, ', 'can you ', 'could you ',
		'would you ', 'i want you to ', 'go ahead and ', 'just ',
		'real quick, ' ) if $imperative;
	return ( '', 'please ', 'hey, ', 'can you tell me ',
		'could you tell me ', 'i want to know ', 'i need to know ',
		'do you know ', 'tell me ', 'quick question: ' );
}

sub guide_distill_tails {
	return ( '', ' please', ' for me' );
}

sub guide_distill_synonyms {
	my @pairs = (
		[ 'show me', 'list' ],
		[ 'find', 'locate' ],
		[ 'search', 'look through' ],
		[ 'where is', "where's" ],
		[ 'what is', "what's" ],
		[ 'open', 'launch' ],
		[ 'play', 'put on' ],
		[ 'list', 'show me' ],
		[ 'tell me', 'show me' ],
		[ 'do i have', 'have i got' ],
		[ 'how much time did i spend', 'how long did i spend' ],
	);
	return @pairs;
}

# One expansion, or the seed question unchanged when the synonym pair did not
# fire. Lead-ins and tails are chosen by index so a rerun is identical; a
# guard keeps the templates grammatical ("please ... please" never happens).
sub guide_distill_expand_question {
	my ($question, $index) = @_;
	my @syn = guide_distill_synonyms();
	my $base = lc($question // '');
	$base =~ s/^\s+|\s+$//g;
	my @leads = guide_distill_leads(guide_distill_is_imperative($base));
	my @tails = guide_distill_tails();
	my $lead = $leads[ $index % scalar @leads ];
	my $tail = $tails[ $index % scalar @tails ];
	my $pair = $syn[ int($index / scalar @leads) % scalar @syn ];
	if ($pair) {
		my ($from, $to) = @{$pair};
		$base =~ s/\Q$from\E/$to/ if index($base, $from) >= 0;
	}
	# Never stack the same words: a lead already in the question is skipped,
	# and a tail is dropped when it would repeat "please" or "for me".
	$lead = '' if length($lead) && index($base, $lead) == 0;
	$tail = '' if $tail =~ /please/ && ($lead =~ /please/ || $base =~ /please/);
	$tail = '' if $tail =~ /for me/ && $base =~ /for me\s*$/;
	my $text = "$lead$base$tail";
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return $text;
}

# Expand every seed into up to $per_seed variants, each tagged with the seed
# position it came from (_seed_ix, used only by the split; stripped on export).
# Variants that come out equal to the seed, or to an earlier variant, are
# dropped, so a seed with few synonyms simply yields fewer rows.
sub guide_distill_offline_rows {
	my ($seeds, $per_seed, %opt) = @_;
	$per_seed = $DEFAULT_PER_SEED
		unless defined $per_seed && $per_seed > 0;
	my $vocab = guide_distill_vocab_hash($opt{'vocab'});
	my $defaults = guide_distill_defaults($seeds);
	my @rows;
	my $ix = 0;
	foreach my $seed ( @{ $seeds || [] } ) {
		my $seed_ix = $ix++;
		next unless ref $seed eq 'HASH';
		my $base = lc($seed->{'question'} // '');
		$base =~ s/\s+/ /g;
		$base =~ s/^\s+|\s+$//g;
		next unless length $base;
		for my $k ( 1 .. $per_seed ) {
			my $text = guide_distill_expand_question($base, $k);
			next if $text eq $base;
			my $row = {
				question => $text,
				topic => $seed->{'topic'} // '',
				window_app => $seed->{'window_app'} // '',
				action => $seed->{'action'} // '',
				_seed_ix => $seed_ix,
			};
			$row = guide_distill_valid_row($row, $vocab, $defaults);
			next unless $row;
			$row->{'_seed_ix'} = $seed_ix;
			push @rows, $row;
		}
	}
	return guide_distill_dedupe(\@rows);
}

# ------------------------------------------------------- reply validation

# First JSON value in a reply: a fenced block, a bare value, or a value after
# the model's prose. Returns undef when nothing decodes.
sub guide_distill_extract_json {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	my @candidates = ($text);
	if ($text =~ /```(?:json)?\s*(.*?)```/s) {
		push @candidates, $1;
	}
	my ($brace, $bracket) = (index($text, '{'), index($text, '['));
	my $start = ($brace >= 0 && ($bracket < 0 || $brace < $bracket)) ? $brace : $bracket;
	if ($start >= 0) {
		my $closer = substr($text, $start, 1) eq '{' ? '}' : ']';
		my $end = rindex($text, $closer);
		push @candidates, substr($text, $start, $end - $start + 1) if $end > $start;
	}
	my $json = JSON::PP->new->allow_nonref;
	foreach my $candidate (@candidates) {
		my $value = eval { $json->decode($candidate) };
		return $value if defined $value;
	}
	return undef;
}

# Turn one model reply into validated rows for the asked action. Accepted
# shapes: a JSON array of strings, an array of objects, or an object with a
# "paraphrases"/"questions" array. Anything else is dropped; an object whose
# action is outside the vocabulary is dropped, never relabelled.
sub guide_distill_rows_from_reply {
	my ($text, $asked_action, $vocab, $defaults) = @_;
	my $value = guide_distill_extract_json($text);
	return () unless defined $value;
	my @items;
	if (ref $value eq 'ARRAY') {
		@items = @{$value};
	}
	elsif (ref $value eq 'HASH') {
		my $list = $value->{'paraphrases'};
		$list = $value->{'questions'} unless ref $list eq 'ARRAY';
		if (ref $list eq 'ARRAY') {
			@items = @{$list};
		}
		else {
			@items = ($value);
		}
	}
	elsif (!ref $value) {
		@items = ($value);
	}
	my $default = $defaults->{$asked_action} || { topic => '', window_app => '' };
	my @rows;
	foreach my $item (@items) {
		my $raw;
		if (!ref $item) {
			$raw = {
				question => "$item",
				action => $asked_action,
				topic => $default->{'topic'},
				window_app => $default->{'window_app'},
			};
		}
		elsif (ref $item eq 'HASH') {
			# A reply that names a different valid action has drifted: drop it
			# rather than relabel it, because the prompt asked for one action.
			my $explicit = $item->{'action'};
			next if defined $explicit && length $explicit
				&& lc("$explicit") ne $asked_action;
			$raw = {
				question => $item->{'question'} // $item->{'text'} // $item->{'q'},
				action => $asked_action,
				topic => $item->{'topic'} // $default->{'topic'},
				window_app => $item->{'window_app'} // $default->{'window_app'},
			};
		}
		else {
			next;
		}
		my $row = guide_distill_valid_row($raw, $vocab, $defaults);
		push @rows, $row if $row;
	}
	return @rows;
}

# ----------------------------------------------------------- local Ollama

# Only a loopback URL is acceptable: the distillation must never leave the box.
sub guide_distill_assert_local {
	my ($url) = @_;
	my $host = $url || '';
	$host =~ s{^[a-z]+://}{}i;
	$host =~ s{[:/?#].*$}{};
	return $host =~ /\A(?:127\.0\.0\.1|localhost|\[::1\])\z/i;
}

sub guide_distill_ua {
	require Mojo::UserAgent;
	return Mojo::UserAgent->new(connect_timeout => 3, inactivity_timeout => 180);
}

# A Mojo transaction whose request timed out has no usable result: calling
# result() croaks the transport error. Inspect the error first so a slow local
# model is a recorded rejection, not a fatal run.
sub guide_distill_tx_error {
	my ($tx) = @_;
	return 'request failed' unless $tx;
	my $error = $tx->error;
	return $error->{'message'} || 'request failed' if $error;
	return undef;
}

# The response, or undef when the transaction failed.
sub guide_distill_tx_response {
	my ($tx) = @_;
	return undef if guide_distill_tx_error($tx);
	return eval { $tx->result };
}

# Installed models with the capabilities Ollama reports. A model that only
# advertises embedding cannot be asked for paraphrases, so it is skipped.
sub guide_distill_ollama_models {
	my ($url) = @_;
	$url ||= $OLLAMA;
	return { error => 'refusing a non-local Ollama URL' } unless guide_distill_assert_local($url);
	my $ua = guide_distill_ua();
	my $tx = eval { $ua->get("$url/api/tags") };
	my $tx_error = guide_distill_tx_error($tx);
	if ($tx_error) {
		my $err = $tx ? $tx_error : ($@ || $tx_error);
		return { error => 'no local Ollama at ' . $url . ' (' . ($err || 'no answer') . ')' };
	}
	my $res = guide_distill_tx_response($tx);
	unless ($res && $res->is_success) {
		return { error => 'no local Ollama at ' . $url . ' ('
			. (($res && $res->message) || 'no answer') . ')' };
	}
	my $body = eval { $res->json };
	return { error => 'unreadable /api/tags reply' } unless ref $body eq 'HASH';
	my @models;
	foreach my $m ( @{ $body->{'models'} || [] } ) {
		next unless ref $m eq 'HASH' && length($m->{'name'} // '');
		push @models, {
			name => $m->{'name'},
			capabilities => [ @{ $m->{'capabilities'} || [] } ],
		};
	}
	return { models => \@models, url => $url };
}

# The model a paraphrase request may use: the named one if it is installed and
# can generate, else the first installed model advertising completion. The
# embedding-only models that ship for the code index are never picked.
sub guide_distill_pick_model {
	my ($models, $preferred) = @_;
	return undef unless ref $models eq 'ARRAY';
	my %by_name = map { $_->{'name'} => $_ } @{$models};
	my $can_complete = sub {
		my ($m) = @_;
		return 0 unless ref $m eq 'HASH';
		return scalar grep { $_ eq 'completion' } @{ $m->{'capabilities'} || [] };
	};
	if (defined $preferred && length $preferred) {
		my $m = $by_name{$preferred};
		return $m->{'name'} if $m && $can_complete->($m);
		return undef;
	}
	foreach my $m (@{$models}) {
		return $m->{'name'} if $can_complete->($m);
	}
	return undef;
}

sub guide_distill_prompt {
	my ($action, $examples, $n) = @_;
	my $example_lines = join('', map { "- $_\n" } @{ $examples || [] });
	my $system = 'You paraphrase questions a person asks their own home assistant. '
		. 'Reply with one JSON object and no commentary.';
	my $user = "Action label: $action\n"
		. "Questions that mean this action in the house ledger:\n$example_lines"
		. "\nWrite $n new English paraphrases of those questions. Each must ask for the same\n"
		. "thing as the examples and must not copy an example verbatim. Vary the wording,\n"
		. "the lead-in and the order of the clauses. Stay inside the action: a question\n"
		. "that belongs to another action is wrong.\n"
		. "Reply only as JSON: {\"paraphrases\": [\"...\", \"...\"]}.";
	return { system => $system, user => $user };
}

sub guide_distill_ollama_chat {
	my ($url, $model, $prompt, %opt) = @_;
	return { error => 'refusing a non-local Ollama URL' } unless guide_distill_assert_local($url);
	my $ua = guide_distill_ua();
	my $payload = {
		model => $model,
		stream => JSON::PP::false,
		options => {
			temperature => 0.8,
			num_predict => $opt{'num_predict'} || 900,
		},
		messages => [
			{ role => 'system', content => $prompt->{'system'} },
			{ role => 'user', content => $prompt->{'user'} },
		],
	};
	my $tx = eval { $ua->post("$url/api/chat" => json => $payload) };
	my $tx_error = guide_distill_tx_error($tx);
	if ($tx_error) {
		return { error => ($tx ? $tx_error : ($@ || $tx_error)) };
	}
	my $res = guide_distill_tx_response($tx);
	unless ($res && $res->is_success) {
		return { error => ($res && $res->message) || 'request failed' };
	}
	my $body = eval { $res->json };
	return { error => 'unreadable /api/chat reply' } unless ref $body eq 'HASH';
	my $content = $body->{'message'}{'content'};
	return { error => 'empty completion' } unless defined $content && length $content;
	return { content => $content };
}

# Ask once per action, validate every row, and report how much was dropped.
sub guide_distill_model_rows {
	my ($seeds, %opt) = @_;
	my $url = $opt{'url'} || $OLLAMA;
	my $vocab = guide_distill_vocab_hash($opt{'vocab'});
	my $defaults = guide_distill_defaults($seeds);
	my $per_action = $opt{'n'} || $DEFAULT_PER_ACTION;
	my %examples;
	foreach my $row ( @{ $seeds || [] } ) {
		next unless ref $row eq 'HASH' && length($row->{'action'} // '');
		push @{ $examples{ $row->{'action'} } }, $row->{'question'};
	}
	my @actions = sort keys %examples;
	my @rows;
	my $asked = 0;
	my @errors;
	foreach my $action (@actions) {
		$asked++;
		my $prompt = guide_distill_prompt($action, $examples{$action}, $per_action);
		my $reply = guide_distill_ollama_chat($url, $opt{'model'}, $prompt);
		if ($reply->{'error'}) {
			push @errors, "$action: $reply->{'error'}";
			next;
		}
		my @accepted = guide_distill_rows_from_reply(
			$reply->{'content'}, $action, $vocab, $defaults);
		if (!@accepted) {
			my $snippet = substr($reply->{'content'}, 0, 120);
			$snippet =~ s/\s+/ /g;
			$snippet =~ s/[^\x20-\x7e]+/ /g;
			push @errors, "$action: reply parsed to no valid row ($snippet)";
		}
		push @rows, @accepted;
	}
	# Blank the categorical features on every third row: a synthetic row that
	# always carries the action's majority topic/app would let a model pass on
	# the categories alone, which the hand-written fixture deliberately avoids.
	my $i = 0;
	foreach my $row (@rows) {
		$i++;
		if ($i % 3 == 0) {
			$row->{'topic'} = '';
			$row->{'window_app'} = '';
		}
	}
	return {
		rows => guide_distill_dedupe(\@rows),
		asked => $asked,
		actions => \@actions,
		errors => \@errors,
	};
}

# One prompt per seed: the model is shown a few questions of the same action
# and asked to rephrase this one, so its variation stays on a real turn instead
# of inventing a class average.
sub guide_distill_seed_prompt {
	my ($action, $question, $examples, $n) = @_;
	my %seen;
	my @examples = grep {
		my $key = guide_distill_question_key($_);
		length($key) && !$seen{$key}++;
	} @{ $examples || [] };
	@examples = @examples[ 0 .. 7 ] if @examples > 8;
	my $example_lines = join('', map { "- $_\n" } @examples);
	my $system = 'You paraphrase questions a person asks their own home assistant. '
		. 'Reply with one JSON object and no commentary.';
	my $user = "Action label: $action\n"
		. "Other questions that mean this action in the house ledger:\n$example_lines"
		. "\nParaphrase this question: $question\n"
		. "Write $n new English paraphrases of it. Each must ask for the same thing\n"
		. "and must not copy the question or an example verbatim. Vary the wording,\n"
		. "the lead-in and the order of the clauses. Stay inside the action: a\n"
		. "question that belongs to another action is wrong.\n"
		. "Reply only as JSON: {\"paraphrases\": [\"...\", \"...\"]}.";
	return { system => $system, user => $user };
}

# Per-seed model generation, bounded so a live run cannot wander: at most
# --max-seeds seeds and --max-seconds wall clock. The chat function is
# injectable so a test exercises the loop, the cap and the validation with no
# network. A paraphrase equal to a seed of the same action is dropped, and
# every accepted row carries the seed position the split uses.
sub guide_distill_model_rows_per_seed {
	my ($seeds, %opt) = @_;
	my $url = $opt{'url'} || $OLLAMA;
	my $vocab = guide_distill_vocab_hash($opt{'vocab'});
	my $defaults = guide_distill_defaults($seeds);
	my $per_seed = defined $opt{'per_seed'} && $opt{'per_seed'} > 0
		? int($opt{'per_seed'}) : 2;
	my $max_seeds = defined $opt{'max_seeds'} && $opt{'max_seeds'} > 0
		? int($opt{'max_seeds'}) : 120;
	my $max_seconds = defined $opt{'max_seconds'} && $opt{'max_seconds'} > 0
		? int($opt{'max_seconds'}) : 1200;
	my $chat = $opt{'chat'} || \&guide_distill_ollama_chat;
	my %examples;
	my %seed_keys;
	foreach my $row ( @{ $seeds || [] } ) {
		next unless ref $row eq 'HASH' && length($row->{'action'} // '');
		my $action = lc($row->{'action'});
		push @{ $examples{$action} }, $row->{'question'}
			if defined $row->{'question'} && !ref $row->{'question'};
		$seed_keys{ $action . "\x00" . guide_distill_question_key($row->{'question'}) } = 1;
	}
	my @rows;
	my @errors;
	my $calls = 0;
	my $seeds_asked = 0;
	my $truncated = '';
	my $t0 = time;
	my $ix = 0;
	foreach my $seed ( @{ $seeds || [] } ) {
		my $seed_ix = $ix++;
		next unless ref $seed eq 'HASH';
		my $seed_row = guide_distill_valid_row($seed, $vocab, $defaults);
		next unless $seed_row;
		if ($seeds_asked >= $max_seeds) { $truncated = 'seed cap'; last }
		if (time - $t0 >= $max_seconds) { $truncated = 'wall clock'; last }
		my $action = $seed_row->{'action'};
		my $prompt = guide_distill_seed_prompt(
			$action, $seed_row->{'question'}, $examples{$action}, $per_seed);
		$calls++;
		$seeds_asked++;
		my $reply = $chat->($url, $opt{'model'}, $prompt, num_predict => 240);
		if ($reply->{'error'}) {
			push @errors, "$action: $reply->{'error'}" if @errors < 20;
			next;
		}
		my @accepted = guide_distill_rows_from_reply(
			$reply->{'content'}, $action, $vocab, $defaults);
		@accepted = @accepted[ 0 .. $per_seed - 1 ] if @accepted > $per_seed;
		if (!@accepted) {
			my $snippet = substr($reply->{'content'}, 0, 120);
			$snippet =~ s/\s+/ /g;
			$snippet =~ s/[^\x20-\x7e]+/ /g;
			push @errors, "$action: reply parsed to no valid row ($snippet)"
				if @errors < 20;
		}
		foreach my $row (@accepted) {
			my $key = $action . "\x00" . guide_distill_question_key($row->{'question'});
			next if $seed_keys{$key};
			$row->{'_seed_ix'} = $seed_ix;
			push @rows, $row;
		}
	}
	my $i = 0;
	foreach my $row (@rows) {
		$i++;
		if ($i % 3 == 0) {
			$row->{'topic'} = '';
			$row->{'window_app'} = '';
		}
	}
	return {
		rows => guide_distill_dedupe(\@rows),
		calls => $calls,
		seeds_asked => $seeds_asked,
		per_seed => $per_seed,
		max_seeds => $max_seeds,
		max_seconds => $max_seconds,
		elapsed => time - $t0,
		truncated => $truncated,
		errors => \@errors,
	};
}

# ---------------------------------------------------------------- split

# Hold out every fourth seed. Grouped by seed, so a held-out seed's
# paraphrases are never in a training set that is scored on that seed.
sub guide_distill_split_seeds {
	my ($seeds) = @_;
	my (@train, @held);
	my $ix = 0;
	foreach my $row ( @{ $seeds || [] } ) {
		my $copy = { %$row, _seed_ix => $ix };
		if ($ix % 4 == 3) { push @held, $copy }
		else { push @train, $copy }
		$ix++;
	}
	return (\@train, \@held);
}

# Synthetic rows derived from a set of seed positions.
sub guide_distill_rows_for_seed_ix {
	my ($rows, $ix_set) = @_;
	return [ grep { defined $_->{'_seed_ix'} && $ix_set->{ $_->{'_seed_ix'} } } @{ $rows || [] } ];
}

# Drop a training paraphrase whose folded question equals a test question:
# a template variant can collide with a hand-written row, and a model must
# never be scored on a question it trained on.
sub guide_distill_remove_leaks {
	my ($train, $test) = @_;
	my %test_key = map { guide_distill_question_key($_->{'question'}) => 1 } @{ $test || [] };
	return [ grep { !$test_key{ guide_distill_question_key($_->{'question'}) } } @{ $train || [] } ];
}

# ------------------------------------------------------------ comparison

sub guide_distill_score {
	my ($kind, $train, $test, %opt) = @_;
	return { error => 'no training rows', accuracy => 0, macro_f1 => 0,
		train => 0, test => scalar @{ $test || [] } } unless @{ $train || [] };
	return { error => 'no test rows', accuracy => 0, macro_f1 => 0,
		train => scalar @{$train}, test => 0 } unless @{ $test || [] };
	my $model;
	my $t0 = time;
	if ($kind eq 'logistic') {
		$model = guide_learn_train_logistic($train,
			dim => $opt{'logistic_dim'} || 4096,
			logistic_epochs => $opt{'logistic_epochs'} || 120,
			lr => 0.5, l2 => 0.001, seed => $opt{'seed'} || 12345,
			features => 'plain');
	}
	elsif ($kind eq 'memory') {
		$model = undef;
	}
	else {
		$model = guide_learn_train_perceptron($train,
			dim => $opt{'dim'} || 4096,
			epochs => $opt{'epochs'} || 8,
			seed => $opt{'seed'} || 12345,
			features => 'plain');
	}
	my $train_s = time - $t0;
	my (@truth, @pred);
	my $t1 = time;
	foreach my $row ( @{$test} ) {
		push @truth, $row->{'action'};
		if ($kind eq 'logistic') {
			push @pred, guide_learn_predict_logistic($model, $row);
		}
		elsif ($kind eq 'memory') {
			my $hit = guide_learn_baseline_predict($row, $train);
			push @pred, $hit->{'action'};
		}
		else {
			push @pred, guide_learn_predict_perceptron($model, $row);
		}
	}
	my $predict_s = time - $t1;
	my $result = {
		model => $kind,
		train => scalar @{$train},
		test => scalar @{$test},
		truth => \@truth,
		pred => \@pred,
		accuracy => guide_learn_accuracy(\@truth, \@pred),
		macro_f1 => guide_learn_macro_f1(\@truth, \@pred),
		train_s => $train_s,
		predict_s => $predict_s,
	};
	if ($kind eq 'memory') {
		$result->{'coverage'} = @truth
			? scalar(grep { defined $_ } @pred) / scalar(@truth) : 0;
		$result->{'model_size'} = scalar(@{$train}) . ' turns';
	}
	else {
		$result->{'coverage'} = 1;
		$result->{'nonzero'} = $model->{'nonzero'};
		$result->{'size_bytes'} = $model->{'size_bytes'};
		$result->{'model_size'} = $model->{'nonzero'} . ' weights ('
			. sprintf('%.1f KB', ($model->{'size_bytes'} || 0) / 1024) . ')';
	}
	return $result;
}

# The experiment: grouped cross-validation over seeds. Every fold holds out a
# quarter of the seeds and trains on the rest, so a held-out seed's paraphrases
# are tested but never trained on. Predictions pool across folds, so the
# hand-written number is over all sixty turns rather than one fifteen-row
# slice, and the per-fold accuracies show the spread.
sub guide_distill_compare {
	my ($seeds, $synth, %opt) = @_;
	my $folds = (defined $opt{'folds'} && $opt{'folds'} > 1)
		? int($opt{'folds'}) : 4;
	my @seed_rows;
	my $ix = 0;
	foreach my $row ( @{ $seeds || [] } ) {
		my $copy = { %$row };
		$copy->{'_seed_ix'} = $ix unless defined $copy->{'_seed_ix'};
		push @seed_rows, $copy;
		$ix++;
	}
	my @specs = (
		{ name => 'seed-only',  test_kind => 'hand-written' },
		{ name => 'seed+synth', test_kind => 'hand-written' },
		{ name => 'synth-only', test_kind => 'hand-written' },
		{ name => 'seed-only',  test_kind => 'synthetic' },
		{ name => 'seed+synth', test_kind => 'synthetic' },
	);
	my @kinds = qw(memory perceptron logistic);
	my %pool;
	foreach my $spec (@specs) {
		my $key = $spec->{'name'} . '|' . $spec->{'test_kind'};
		$pool{$key} = {
			truth => [],
			pred => { map { $_ => [] } @kinds },
			fold_accuracy => { map { $_ => [] } @kinds },
			train_rows => 0,
			folds => 0,
		};
	}

	my $synth_train_total = 0;
	for my $fold ( 0 .. $folds - 1 ) {
		my (@train_seeds, @test_seeds);
		foreach my $row (@seed_rows) {
			if ($row->{'_seed_ix'} % $folds == $fold) { push @test_seeds, $row }
			else { push @train_seeds, $row }
		}
		next unless @test_seeds && @train_seeds;
		my %train_ix = map { $_->{'_seed_ix'} => 1 } @train_seeds;
		my %test_ix = map { $_->{'_seed_ix'} => 1 } @test_seeds;
		my $synth_train = guide_distill_rows_for_seed_ix($synth, \%train_ix);
		my $synth_test = guide_distill_rows_for_seed_ix($synth, \%test_ix);
		$synth_train_total += scalar @{$synth_train};
		foreach my $spec (@specs) {
			my $key = $spec->{'name'} . '|' . $spec->{'test_kind'};
			my $test = $spec->{'test_kind'} eq 'synthetic'
				? $synth_test : \@test_seeds;
			my $train;
			if ($spec->{'name'} eq 'synth-only') { $train = $synth_train }
			elsif ($spec->{'name'} eq 'seed+synth') {
				$train = [ @train_seeds, @{$synth_train} ];
			}
			else { $train = \@train_seeds }
			$train = guide_distill_remove_leaks($train, $test);
			next unless @{$train} && @{$test};
			my $acc = $pool{$key};
			$acc->{'train_rows'} += scalar @{$train};
			$acc->{'folds'}++;
			push @{ $acc->{'truth'} }, map { $_->{'action'} } @{$test};
			foreach my $kind (@kinds) {
				my $scored = guide_distill_score($kind, $train, $test, %opt);
				push @{ $acc->{'pred'}{$kind} }, @{ $scored->{'pred'} };
				push @{ $acc->{'fold_accuracy'}{$kind} }, $scored->{'accuracy'};
				$acc->{'last'}{$kind} = $scored;
			}
		}
	}

	my @conditions;
	foreach my $spec (@specs) {
		my $key = $spec->{'name'} . '|' . $spec->{'test_kind'};
		my $acc = $pool{$key};
		next unless $acc->{'folds'};
		my @models;
		foreach my $kind (@kinds) {
			my $pred = $acc->{'pred'}{$kind};
			my $last = $acc->{'last'}{$kind} || {};
			my $coverage = @{ $acc->{'truth'} }
				? scalar(grep { defined $_ } @{$pred}) / scalar @{ $acc->{'truth'} }
				: 0;
			push @models, {
				kind => $kind,
				accuracy => guide_learn_accuracy($acc->{'truth'}, $pred),
				macro_f1 => guide_learn_macro_f1($acc->{'truth'}, $pred),
				coverage => $coverage,
				train => $acc->{'train_rows'} / $acc->{'folds'},
				test => scalar @{ $acc->{'truth'} },
				folds => $acc->{'folds'},
				fold_accuracy => $acc->{'fold_accuracy'}{$kind},
				model_size => $last->{'model_size'},
				size_bytes => $last->{'size_bytes'},
				nonzero => $last->{'nonzero'},
			};
		}
		push @conditions, {
			name => $spec->{'name'},
			test_kind => $spec->{'test_kind'},
			train_rows => int($acc->{'train_rows'} / $acc->{'folds'} + 0.5),
			test_rows => scalar @{ $acc->{'truth'} },
			models => \@models,
		};
	}

	# Paired flips on the hand-written turns: the same held-out questions, so
	# a +1 accuracy is a fixed question and a -1 is a broken one. This is the
	# honest size of the effect on sixty rows, where one row is 1.7 points.
	my %by_key = map {
		($_->{'name'} . '|' . $_->{'test_kind'}) => $_
	} @conditions;
	my %flips;
	my $base = $by_key{'seed-only|hand-written'};
	my $aug = $by_key{'seed+synth|hand-written'};
	if ($base && $aug) {
		foreach my $kind (@kinds) {
			my ($base_model) = grep { $_->{'kind'} eq $kind } @{ $base->{'models'} };
			my ($aug_model) = grep { $_->{'kind'} eq $kind } @{ $aug->{'models'} };
			next unless $base_model && $aug_model;
			my $key = 'seed-only|hand-written';
			my $a_pred = $pool{$key}{'pred'}{$kind};
			my $b_pred = $pool{'seed+synth|hand-written'}{'pred'}{$kind};
			my $truth = $pool{$key}{'truth'};
			my ($fixed, $broke) = (0, 0);
			for my $i ( 0 .. $#{$truth} ) {
				my $a_right = defined $a_pred->[$i] && $a_pred->[$i] eq $truth->[$i];
				my $b_right = defined $b_pred->[$i] && $b_pred->[$i] eq $truth->[$i];
				$fixed++ if !$a_right && $b_right;
				$broke++ if $a_right && !$b_right;
			}
			$flips{$kind} = { fixed => $fixed, broke => $broke };
		}
	}

	return {
		protocol => {
			seeds => scalar @seed_rows,
			folds => $folds,
			split => 'grouped',
			primary_test => 'hand-written',
			synthetic => scalar @{$synth},
			synthetic_train => $folds
				? int($synth_train_total / $folds + 0.5) : 0,
			holdout => "grouped $folds-fold over seeds, paraphrases kept "
				. 'with their seed',
			models => [ 'memory (production)', 'perceptron', 'logistic' ],
			dim => $opt{'dim'} || 4096,
			epochs => $opt{'epochs'} || 8,
			logistic_dim => $opt{'logistic_dim'} || 4096,
			logistic_epochs => $opt{'logistic_epochs'} || 120,
			seed => $opt{'seed'} || 12345,
		},
		hand_flips => \%flips,
		conditions => \@conditions,
	};
}

sub guide_distill_class_mix {
	my ($rows) = @_;
	my %count;
	foreach my $row ( @{ $rows || [] } ) {
		next unless ref $row eq 'HASH';
		my $action = lc($row->{'action'} // '');
		$count{$action}++ if length $action;
	}
	return \%count;
}

# The honest split for a live ledger: the oldest rows train and the newest rows
# are the held-out real turns, because a person's phrasing drifts and a grouped
# fold over a class can leak same-day near-duplicates across the boundary. One
# chronological cut, no pooling, so the test rows are exactly the turns the
# router has never seen. Synthetic rows derived from a held-out seed never
# train, and a training row that duplicates a test question is removed.
sub guide_distill_compare_chrono {
	my ($seeds, $synth, %opt) = @_;
	my @seed_rows;
	my $ix = 0;
	foreach my $row ( @{ $seeds || [] } ) {
		my $copy = { %$row };
		$copy->{'_seed_ix'} = $ix unless defined $copy->{'_seed_ix'};
		push @seed_rows, $copy;
		$ix++;
	}
	my $n = scalar @seed_rows;
	my $protocol = {
		seeds => $n,
		folds => 0,
		split => 'chronological',
		primary_test => 'real',
		synthetic => scalar @{ $synth || [] },
		synthetic_train => 0,
		models => [ 'memory (production)', 'perceptron', 'logistic' ],
		dim => $opt{'dim'} || 4096,
		epochs => $opt{'epochs'} || 8,
		logistic_dim => $opt{'logistic_dim'} || 4096,
		logistic_epochs => $opt{'logistic_epochs'} || 120,
		seed => $opt{'seed'} || 12345,
	};
	return { protocol => $protocol, conditions => [], hand_flips => {},
		class_mix => { train => {}, test => {} } } unless $n >= 2;

	my $frac = defined $opt{'holdout_frac'}
		&& $opt{'holdout_frac'} > 0 && $opt{'holdout_frac'} < 1
		? $opt{'holdout_frac'} : 0.3;
	my $hold = int($n * $frac + 0.5);
	$hold = 1 if $hold < 1;
	$hold = $n - 1 if $hold >= $n;
	my $cut = $n - $hold;
	my @train_seeds = @seed_rows[ 0 .. $cut - 1 ];
	my @test_seeds = @seed_rows[ $cut .. $n - 1 ];
	my %train_ix = map { $_->{'_seed_ix'} => 1 } @train_seeds;
	my %test_ix = map { $_->{'_seed_ix'} => 1 } @test_seeds;
	my $synth_train = guide_distill_rows_for_seed_ix($synth, \%train_ix);
	my $synth_test = guide_distill_rows_for_seed_ix($synth, \%test_ix);

	$protocol->{'holdout_frac'} = $frac;
	$protocol->{'train_rows'} = scalar @train_seeds;
	$protocol->{'holdout_rows'} = scalar @test_seeds;
	$protocol->{'synthetic_train'} = scalar @{$synth_train};
	$protocol->{'holdout'} = sprintf(
		'chronological: oldest %d seeds train, newest %d are held out',
		scalar @train_seeds, scalar @test_seeds);

	my @specs = (
		{ name => 'seed-only',  source => 'seed' },
		{ name => 'seed+synth', source => 'both' },
		{ name => 'synth-only', source => 'synth' },
	);
	my @kinds = qw(memory perceptron logistic);
	my @test_sets = (
		{ kind => 'real', rows => \@test_seeds },
		{ kind => 'synthetic', rows => $synth_test },
	);
	my (@conditions, %pool);
	foreach my $spec (@specs) {
		my $train = $spec->{'source'} eq 'synth' ? $synth_train
			: $spec->{'source'} eq 'both'
			? [ @train_seeds, @{$synth_train} ]
			: \@train_seeds;
		foreach my $set (@test_sets) {
			my $test = $set->{'rows'};
			next unless @{$train} && @{$test};
			my $clean = guide_distill_remove_leaks($train, $test);
			next unless @{$clean};
			my @models;
			my %pred;
			foreach my $kind (@kinds) {
				my $scored = guide_distill_score($kind, $clean, $test, %opt);
				push @models, {
					kind => $kind,
					accuracy => $scored->{'accuracy'},
					macro_f1 => $scored->{'macro_f1'},
					coverage => $scored->{'coverage'},
					train => $scored->{'train'},
					test => $scored->{'test'},
					folds => 1,
					fold_accuracy => [ $scored->{'accuracy'} ],
					model_size => $scored->{'model_size'},
					size_bytes => $scored->{'size_bytes'},
					nonzero => $scored->{'nonzero'},
				};
				$pred{$kind} = $scored->{'pred'};
			}
			push @conditions, {
				name => $spec->{'name'},
				test_kind => $set->{'kind'},
				train_rows => scalar @{$clean},
				test_rows => scalar @{$test},
				models => \@models,
			};
			$pool{ $spec->{'name'} . '|' . $set->{'kind'} } = {
				truth => [ map { $_->{'action'} } @{$test} ],
				pred => \%pred,
			};
		}
	}

	my %flips;
	my $base = $pool{'seed-only|real'};
	my $aug = $pool{'seed+synth|real'};
	if ($base && $aug) {
		foreach my $kind (@kinds) {
			my ($fixed, $broke) = (0, 0);
			my $truth = $base->{'truth'};
			for my $i ( 0 .. $#{$truth} ) {
				my $a = $base->{'pred'}{$kind}[$i];
				my $b = $aug->{'pred'}{$kind}[$i];
				my $a_right = defined $a && $a eq $truth->[$i];
				my $b_right = defined $b && $b eq $truth->[$i];
				$fixed++ if !$a_right && $b_right;
				$broke++ if $a_right && !$b_right;
			}
			$flips{$kind} = { fixed => $fixed, broke => $broke };
		}
	}

	return {
		protocol => $protocol,
		hand_flips => \%flips,
		conditions => \@conditions,
		class_mix => {
			train => guide_distill_class_mix(\@train_seeds),
			test => guide_distill_class_mix(\@test_seeds),
		},
	};
}

sub guide_distill_pct {
	my ($x) = @_;
	return '-' unless defined $x;
	return sprintf('%.0f%%', 100 * $x);
}

sub guide_distill_report_text {
	my ($result, %meta) = @_;
	my @out;
	my $p = $result->{'protocol'} || {};
	push @out, '== data ==';
	push @out, 'seeds: ' . ($p->{'seeds'} // 0) . ' labelled turns ('
		. ($meta{'source'} || 'fixture') . ')';
	push @out, 'synthetic: ' . ($p->{'synthetic'} // 0) . ' rows from '
		. ($meta{'generator'} || 'the template expander');
	if (ref $result->{'vocabulary'} eq 'ARRAY') {
		push @out, 'vocabulary: ' . join(', ', @{ $result->{'vocabulary'} })
			. ' (minimum ' . ($result->{'min_action_rows'} // 0) . ' rows per action)';
	}
	if (ref $result->{'action_counts'} eq 'HASH') {
		my $c = $result->{'action_counts'};
		push @out, 'labelled rows per action: '
			. join(', ', map { "$_ $c->{$_}" } sort keys %{$c});
		if (ref $result->{'dropped_actions'} eq 'ARRAY'
			&& @{ $result->{'dropped_actions'} }) {
			push @out, 'dropped as too thin: '
				. join(', ', @{ $result->{'dropped_actions'} });
		}
	}
	if (($p->{'split'} // 'grouped') eq 'chronological') {
		push @out, 'split: ' . ($p->{'holdout'} || 'chronological')
			. ', ' . ($p->{'synthetic_train'} // 0) . ' synthetic rows in train';
	}
	else {
		push @out, 'split: ' . ($p->{'holdout'} || '') . ' - '
			. ($p->{'folds'} // 0) . ' folds, each training on about '
			. ($p->{'synthetic_train'} // 0) . ' synthetic rows plus the '
			. 'remaining seeds';
	}
	my $mix = $result->{'class_mix'};
	if (ref $mix eq 'HASH' && ref $mix->{'test'} eq 'HASH') {
		my $fmt = sub {
			my ($c) = @_;
			return join(', ', map { "$_ $c->{$_}" } sort keys %{$c});
		};
		push @out, 'class mix: train {' . $fmt->($mix->{'train'} || {})
			. '} test {' . $fmt->($mix->{'test'}) . '}';
	}
	push @out, 'models: hashed perceptron (dim ' . ($p->{'dim'} // 0) . ', '
		. ($p->{'epochs'} // 0) . ' epochs), logistic (dim '
		. ($p->{'logistic_dim'} // 0) . ', ' . ($p->{'logistic_epochs'} // 0)
		. ' epochs), production weighted memory';
	push @out, '';
	push @out, '== results ==';
	push @out, sprintf('%-11s %-12s %-18s %8s %9s %10s',
		'train', 'test', 'model', 'accuracy', 'macro-F1', 'train/fold');
	foreach my $cond ( @{ $result->{'conditions'} || [] } ) {
		foreach my $m ( @{ $cond->{'models'} } ) {
			push @out, sprintf('%-11s %-12s %-18s %8s %9s %10d',
				$cond->{'name'}, $cond->{'test_kind'}, $m->{'kind'},
				guide_distill_pct($m->{'accuracy'}),
				sprintf('%.2f', $m->{'macro_f1'} // 0),
				$m->{'train'});
		}
	}
	# The headline: the primary real-test slice, seed-only versus seed+synthetic.
	my $primary = $p->{'primary_test'} || 'hand-written';
	my $primary_label = $primary eq 'real' ? 'held-out real turns'
		: $primary eq 'synthetic' ? 'held-out synthetic turns'
		: 'hand-written turns';
	my %hand;
	foreach my $cond ( @{ $result->{'conditions'} || [] } ) {
		next unless ($cond->{'test_kind'} // '') eq $primary;
		foreach my $m ( @{ $cond->{'models'} } ) {
			$hand{ $cond->{'name'} }{ $m->{'kind'} } = $m;
		}
	}
	if ($hand{'seed-only'} && $hand{'seed+synth'}) {
		push @out, '';
		push @out, "== on the $primary_label ==";
		foreach my $kind (qw(memory perceptron logistic)) {
			my $a = $hand{'seed-only'}{$kind};
			my $b = $hand{'seed+synth'}{$kind};
			next unless $a && $b;
			my $d = $b->{'accuracy'} - $a->{'accuracy'};
			my $flip = $result->{'hand_flips'}{$kind} || {};
			push @out, sprintf('%-10s accuracy %s -> %s (%+.2f), macro-F1 %.2f -> %.2f'
				. ' [fixed %d, broke %d of %d]',
				$kind, guide_distill_pct($a->{'accuracy'}),
				guide_distill_pct($b->{'accuracy'}), $d,
				$a->{'macro_f1'}, $b->{'macro_f1'},
				$flip->{'fixed'} // 0, $flip->{'broke'} // 0,
				$a->{'test'} // 0);
		}
		my $p = $hand{'seed+synth'}{'perceptron'};
		if ($p && ref $p->{'fold_accuracy'} eq 'ARRAY'
			&& @{ $p->{'fold_accuracy'} } > 1) {
			push @out, 'perceptron fold accuracies (seed+synth): '
				. join(' ', map { sprintf('%.2f', $_) } @{ $p->{'fold_accuracy'} });
		}
	}
	push @out, '';
	push @out, 'A synthetic-trained model can flatter itself: the synthetic test slice is';
	push @out, 'scored on paraphrases of held-out seeds, not real turns. Judge the';
	push @out, 'real turns, and re-run --live before trusting any change.';
	return join("\n", @out) . "\n";
}

# --------------------------------------------------------------- export

# Strip the internal seed position so the file is exactly the fixture's shape.
sub guide_distill_export_rows {
	my ($rows) = @_;
	return [ map {
		{
			question => $_->{'question'},
			topic => $_->{'topic'},
			window_app => $_->{'window_app'},
			action => $_->{'action'},
		}
	} @{ $rows || [] } ];
}

# ------------------------------------------------------------- self-test

sub guide_distill_self_test {
	my @fail;
	my $ok = sub {
		my ($cond, $name) = @_;
		push @fail, $name unless $cond;
		print(($cond ? 'ok - ' : 'not ok - ') . $name . "\n");
		return $cond;
	};

	my $vocab_list = guide_distill_vocabulary();
	my $vocab = guide_distill_vocab_hash($vocab_list);
	$ok->(scalar(@{$vocab_list}) == 10, 'the closed vocabulary has ten actions');
	$ok->(!exists $vocab->{'calendar'} && exists $vocab->{'agenda'},
		'the vocabulary holds the fixture actions and nothing else');

	my $seeds = guide_learn_fixture_rows();
	my $rows_a = guide_distill_offline_rows($seeds, 4);
	my $rows_b = guide_distill_offline_rows($seeds, 4);
	$ok->(scalar(@{$rows_a}) > 100, 'the expander yields a usable corpus');
	$ok->(scalar(@{$rows_a}) == scalar(@{$rows_b})
		&& join("\n", map { $_->{'question'} } @{$rows_a})
			eq join("\n", map { $_->{'question'} } @{$rows_b}),
		'the expander is deterministic');
	my %seen_actions;
	my %seen_questions;
	my $all_valid = 1;
	foreach my $row ( @{$rows_a} ) {
		$all_valid = 0 unless $vocab->{ $row->{'action'} } && length $row->{'question'};
		$seen_actions{ $row->{'action'} }++;
		my $key = $row->{'action'} . "\x00" . guide_distill_question_key($row->{'question'});
		$all_valid = 0 if $seen_questions{$key}++;
	}
	$ok->($all_valid, 'every expanded row is valid and unique');
	$ok->(scalar(keys %seen_actions) == 10, 'the expander covers all ten actions');

	$ok->(!guide_distill_valid_row(
		{ question => 'open the calendar', action => 'calendar' }, $vocab, {}),
		'an unknown action is dropped');
	$ok->(!guide_distill_valid_row(
		{ question => '   ', action => 'money' }, $vocab, {}),
		'an empty question is dropped');
	$ok->(!guide_distill_valid_row({ question => 'x', action => 'money' }, $vocab, {}),
		'a one-character question is dropped');

	my $defaults = guide_distill_defaults($seeds);
	my @fenced = guide_distill_rows_from_reply(
		"Here you go:\n```json\n{\"paraphrases\": [\"what's my balance\", \"how much cash do i have\"]}\n```",
		'money', $vocab, $defaults);
	$ok->(scalar(@fenced) == 2, 'a fenced JSON object parses to rows');
	$ok->($fenced[0]{'action'} eq 'money', 'string paraphrases take the asked action');
	my @mixed = guide_distill_rows_from_reply(
		'[{"question":"what is on my calendar today","action":"agenda"},'
		. '{"question":"open the calendar","action":"open_app"},'
		. '{"question":"this has no action"},"where is the document"]',
		'agenda', $vocab, $defaults);
	$ok->(scalar(@mixed) == 3,
		'an object naming a different action is dropped, not relabelled');
	$ok->(scalar(grep { $_->{'action'} eq 'open_app' } @mixed) == 0,
		'no row keeps the drifted action');
	$ok->($mixed[2]{'action'} eq 'agenda', 'a bare string still takes the asked action');
	my @junk = guide_distill_rows_from_reply('no json here', 'money', $vocab, $defaults);
	$ok->(scalar(@junk) == 0, 'a reply with no JSON yields no rows');

	my ($train_seeds, $held_seeds) = guide_distill_split_seeds($seeds);
	$ok->(scalar(@{$train_seeds}) == 45 && scalar(@{$held_seeds}) == 15,
		'every fourth seed is held out');
	$ok->(scalar(keys %{ { map { $_->{'_seed_ix'} => 1 } @{$held_seeds} } }) == 15,
		'the held-out seeds keep distinct positions');

	my $result = guide_distill_compare($seeds, $rows_a,
		dim => 512, epochs => 3, logistic_dim => 512, logistic_epochs => 10);
	my $p = $result->{'protocol'};
	$ok->($p->{'folds'} == 4 && $p->{'synthetic_train'} > 0,
		'four folds each get synthetic training rows');
	$ok->(scalar(@{ $result->{'conditions'} }) == 5, 'five conditions are scored');
	my ($hand_only) = grep {
		$_->{'name'} eq 'seed-only' && $_->{'test_kind'} eq 'hand-written'
	} @{ $result->{'conditions'} };
	$ok->($hand_only && $hand_only->{'test_rows'} == 60,
		'the hand-written slice pools all sixty seeds across folds');
	my $bounded = 1;
	foreach my $cond ( @{ $result->{'conditions'} } ) {
		foreach my $m ( @{ $cond->{'models'} } ) {
			$bounded = 0 if !defined $m->{'accuracy'} || $m->{'accuracy'} < 0 || $m->{'accuracy'} > 1;
			$bounded = 0 if !defined $m->{'macro_f1'} || $m->{'macro_f1'} < 0 || $m->{'macro_f1'} > 1;
			$bounded = 0 if $m->{'error'};
		}
	}
	$ok->($bounded, 'every condition scores an accuracy and a macro-F1 in [0,1]');
	my ($synth_only) = grep { $_->{'name'} eq 'synth-only' } @{ $result->{'conditions'} };
	$ok->($synth_only && $synth_only->{'train_rows'} > 0,
		'a synthetic-only training set is scored');

	# The grouped split must keep a held-out seed's paraphrase out of training.
	my $leak = 0;
	my ($tr, $he) = guide_distill_split_seeds($seeds);
	my %train_ix = map { $_->{'_seed_ix'} => 1 } @{$tr};
	foreach my $row ( @{ guide_distill_rows_for_seed_ix($rows_a, { map { $_->{'_seed_ix'} => 1 } @{$he} }) } ) {
		$leak++ if $train_ix{ $row->{'_seed_ix'} };
	}
	$ok->($leak == 0, 'no synthetic test row comes from a training seed');

	my $dirty = guide_distill_remove_leaks(
		[ { question => 'Play The Test Band', action => 'play_music' },
		  { question => 'play jazz', action => 'play_music' } ],
		[ { question => 'play the test band', action => 'play_music' } ]);
	$ok->(scalar(@{$dirty}) == 1 && $dirty->[0]{'question'} eq 'play jazz',
		'a training row that duplicates a test question is removed');

	# The live vocabulary is the ledger's own action set, not the fixture's.
	my $live_vocab = guide_distill_vocabulary(
		[ { action => 'app' }, { action => 'APP' }, { action => 'say' } ]);
	$ok->(join(',', @{$live_vocab}) eq 'app,say',
		'the vocabulary is parameterised by the seed rows');
	my ($kept, $counts, $dropped) = guide_distill_filter_actions(
		[ { action => 'app' }, { action => 'app' }, { action => 'say' } ], 2);
	$ok->(scalar(@{$kept}) == 2 && $counts->{'app'} == 2
		&& join(',', @{$dropped}) eq 'say',
		'the minimum row count drops a thin action');

	# Per-seed generation: the loop caps, tags and validates with no network.
	my $stub_calls = 0;
	my $stub = sub {
		$stub_calls++;
		return { content => '{"paraphrases": ["please tell me my balance",'
			. ' "what is my account balance?"]}' };
	};
	my $gen = guide_distill_model_rows_per_seed($seeds,
		vocab => $vocab_list, model => 'stub', per_seed => 2,
		max_seeds => 3, chat => $stub);
	$ok->($gen->{'calls'} == 3 && $gen->{'seeds_asked'} == 3
		&& $gen->{'truncated'} eq 'seed cap',
		'the per-seed loop honours the seed cap');
	my $missing_ix = grep { !defined $_->{'_seed_ix'} } @{ $gen->{'rows'} };
	my $past_cap = grep { $_->{'_seed_ix'} > 2 } @{ $gen->{'rows'} };
	$ok->(scalar(@{ $gen->{'rows'} }) > 0 && $missing_ix == 0,
		'every per-seed row keeps its seed position');
	$ok->($past_cap == 0,
		'no per-seed row comes from a seed past the cap');

	# Chronological split: the newest 30% are the held-out real turns.
	my $chrono = guide_distill_compare_chrono($seeds, $rows_a,
		dim => 512, epochs => 3, logistic_dim => 512, logistic_epochs => 10,
		holdout_frac => 0.3);
	$ok->(($chrono->{'protocol'}{'split'} // '') eq 'chronological',
		'the chronological comparison names its split');
	$ok->($chrono->{'protocol'}{'holdout_rows'} == 18
		&& $chrono->{'protocol'}{'train_rows'} == 42,
		'the chronological split holds out the newest 30%');
	my $mix_train = $chrono->{'class_mix'}{'train'} || {};
	my $mix_test = $chrono->{'class_mix'}{'test'} || {};
	$ok->((eval { my $s = 0; $s += $_ for values %{$mix_train}; $s }) == 42
		&& (eval { my $s = 0; $s += $_ for values %{$mix_test}; $s }) == 18,
		'the class mix counts the train and test rows');
	my ($real_cond) = grep {
		$_->{'name'} eq 'seed-only' && $_->{'test_kind'} eq 'real'
	} @{ $chrono->{'conditions'} };
	$ok->($real_cond && $real_cond->{'test_rows'} == 18,
		'the real held-out slice is scored');

	my $json = eval { JSON::PP->new->canonical->encode(guide_distill_export_rows($rows_a)); 1 };
	$ok->($json, 'the corpus exports as JSON');

	return scalar(@fail) ? 1 : 0;
}

# ------------------------------------------------------------------- CLI

sub guide_distill_usage {
	return <<'USAGE';
guide_learn_distill.pl - synthetic paraphrases for the Guide's action router (read-only)

  perl scripts/guide_learn_distill.pl [--dry-run] [--self-test]
      [--n N] [--per-seed N] [--out PATH] [--out-limit N] [--model NAME]
      [--url URL] [--live] [--db PATH] [--folds N] [--epochs N] [--dim N]
      [--logistic-dim N] [--logistic-epochs N] [--seed N] [--json]
      [--seed-calls] [--max-seeds N] [--max-seconds N]
      [--min-action-rows N] [--chrono] [--holdout-frac F] [--help]

  (no flags)    ask a local Ollama model for paraphrases, then compare; with
                no local generative model, fall back to the template expander
                and say so
  --dry-run     no model, no network: the deterministic template expander
  --self-test   internal assertions over expander, validator, parser,
                per-seed loop, split and comparison; no network
  --n N         paraphrases requested per action in model mode (default 12)
  --per-seed N  variants per seed in template mode, and paraphrases requested
                per seed in --seed-calls mode (default 4; use 2 for a bounded
                live run)
  --out PATH    write the generated corpus there as JSON (fixture row shape)
  --out-limit N write only the first N rows (a small committed sample)
  --model NAME  a local Ollama model; only 127.0.0.1/localhost is accepted
  --url URL     the local Ollama base URL (default http://127.0.0.1:11434)
  --live        seed from guide_turn instead of the fixture (opened mode=ro)
                and use the ledger's own actions as the closed vocabulary
  --db PATH     the ledger to read with --live
  --seed-calls  model mode asks once per seed rather than once per action
  --max-seeds N cap the seeds a --seed-calls run asks about (default 120)
  --max-seconds N  wall-clock cap for a --seed-calls run (default 1200)
  --min-action-rows N  drop an action with fewer labelled rows (default 5)
  --folds N     grouped cross-validation folds over seeds (default 4)
  --chrono      chronological split instead of grouped folds: oldest 70% train,
                newest 30% are the held-out real turns
  --holdout-frac F  newest fraction held out by --chrono (default 0.3)
  --epochs N    perceptron epochs (default 8)
  --dim N       perceptron buckets (default 4096)
  --logistic-dim N    logistic buckets (default 4096)
  --logistic-epochs N logistic epochs (default 120)
  --seed N      shuffle and init seed (default 12345)
  --json        print the comparison as one JSON object

Trains the production weighted memory, the hashed perceptron and the
multinomial logistic regression from scripts/guide_learn_bench.pl on
seed-only and seed+synthetic sets, and scores them on held-out real turns
(--chrono) or the fixture's hand-written slice, plus a synthetic slice.
Writes nothing unless --out is given.
USAGE
}

sub guide_distill_main {
	my (@argv) = @_;
	my ($dry_run, $self_test, $n, $per_seed, $out, $out_limit, $model, $url, $live, $db);
	my ($folds, $epochs, $dim, $logistic_dim, $logistic_epochs, $seed, $json, $help);
	my ($seed_calls, $max_seeds, $max_seconds, $min_action_rows, $chrono, $holdout_frac);
	$n = $DEFAULT_PER_ACTION;
	$per_seed = $DEFAULT_PER_SEED;
	$url = $OLLAMA;
	$epochs = 8;
	$dim = 4096;
	$logistic_dim = 4096;
	$logistic_epochs = 120;
	$seed = 12345;
	$folds = 4;
	$out_limit = 0;
	$max_seeds = 120;
	$max_seconds = 1200;
	$min_action_rows = 5;
	$holdout_frac = 0.3;
	GetOptions(
		'dry-run'      => \$dry_run,
		'self-test'    => \$self_test,
		'n=i'          => \$n,
		'per-seed=i'   => \$per_seed,
		'out=s'        => \$out,
		'out-limit=i'  => \$out_limit,
		'model=s'      => \$model,
		'url=s'        => \$url,
		'live'         => \$live,
		'db=s'         => \$db,
		'seed-calls'   => \$seed_calls,
		'max-seeds=i'  => \$max_seeds,
		'max-seconds=i' => \$max_seconds,
		'min-action-rows=i' => \$min_action_rows,
		'chrono'       => \$chrono,
		'holdout-frac=f' => \$holdout_frac,
		'folds=i'      => \$folds,
		'epochs=i'     => \$epochs,
		'dim=i'        => \$dim,
		'logistic-dim=i'    => \$logistic_dim,
		'logistic-epochs=i' => \$logistic_epochs,
		'seed=i'       => \$seed,
		'json'         => \$json,
		'help|h'       => \$help,
	) or do { print STDERR "run --help for usage\n"; return 2 };

	if ($help) {
		print guide_distill_usage();
		return 0;
	}

	if ($self_test) {
		my $failed = guide_distill_self_test();
		print $failed ? "self-test failed\n" : "self-test passed\n";
		return $failed ? 1 : 0;
	}

	unless (guide_distill_assert_local($url)) {
		print STDERR "guide-learn-distill: refusing a non-local Ollama URL ($url)\n";
		return 2;
	}

	my ($seeds, $source, $volume);
	if ($live) {
		my $l = guide_learn_load_live($db);
		if ($l->{'error'}) {
			print STDERR 'guide-learn-distill: ' . $l->{'error'} . "\n";
			$seeds = [];
			$source = 'live';
		}
		else {
			$seeds = $l->{'rows'};
			$volume = $l->{'volume'};
			$source = 'guide_turn (read-only)';
		}
	}
	else {
		$seeds = guide_learn_fixture_rows();
		$source = 'fixture';
	}

	my ($counts, $dropped) = ({}, []);
	($seeds, $counts, $dropped) =
		guide_distill_filter_actions($seeds, $min_action_rows);
	my $vocab = guide_distill_vocabulary($seeds);

	my $generator = 'the template expander';
	my $synthetic;
	my $model_notes = [];
	my $generation_meta;
	if ($dry_run) {
		$synthetic = guide_distill_offline_rows($seeds, $per_seed, vocab => $vocab);
		$generation_meta = {
			mode => 'template', per_seed => $per_seed,
			rows => scalar @{$synthetic},
		};
	}
	else {
		my $tags = guide_distill_ollama_models($url);
		my $picked = $tags->{'error'} ? undef : guide_distill_pick_model($tags->{'models'}, $model);
		if (!$picked) {
			my $why = $tags->{'error'} || 'no installed model advertises completion';
			$why .= '; installed: ' . join(', ', map { $_->{'name'} } @{ $tags->{'models'} || [] })
				if !$tags->{'error'};
			if (defined $model && length $model) {
				print STDERR "guide-learn-distill: --model $model is not a usable local "
					. "model ($why)\n";
				return 2;
			}
			print STDERR "guide-learn-distill: no local generative Ollama model ($why)\n"
				. "Falling back to the deterministic template expander; the numbers below are\n"
				. "template-generated, not model-generated.\n";
			$model_notes = [ 'no local generative model: ' . $why ];
			$dry_run = 1;
			$synthetic = guide_distill_offline_rows($seeds, $per_seed, vocab => $vocab);
			$generation_meta = {
				mode => 'template-fallback', per_seed => $per_seed,
				rows => scalar @{$synthetic},
			};
		}
		else {
			$generator = "local Ollama model $picked";
			my $asked;
			if ($seed_calls) {
				$asked = guide_distill_model_rows_per_seed($seeds,
					model => $picked, url => $url, per_seed => $per_seed,
					max_seeds => $max_seeds, max_seconds => $max_seconds,
					vocab => $vocab);
				$generation_meta = {
					mode => 'model-per-seed', model => $picked,
					per_seed => $asked->{'per_seed'},
					max_seeds => $asked->{'max_seeds'},
					max_seconds => $asked->{'max_seconds'},
					calls => $asked->{'calls'},
					seeds_asked => $asked->{'seeds_asked'},
					elapsed_s => $asked->{'elapsed'},
					truncated => $asked->{'truncated'},
					rows => scalar @{ $asked->{'rows'} },
				};
			}
			else {
				$asked = guide_distill_model_rows($seeds,
					model => $picked, url => $url, n => $n, vocab => $vocab);
				$generation_meta = {
					mode => 'model-per-action', model => $picked,
					per_action => $n, asked => $asked->{'asked'},
					rows => scalar @{ $asked->{'rows'} },
				};
			}
			$synthetic = $asked->{'rows'};
			$model_notes = $asked->{'errors'};
			if (!@{$synthetic}) {
				print STDERR "guide-learn-distill: $picked returned no valid paraphrase\n"
					. "(" . join('; ', @{$model_notes}) . ")\n";
				return 3;
			}
			print STDERR "guide-learn-distill: rejected replies: "
				. join('; ', @{$model_notes}) . "\n" if @{$model_notes};
		}
	}

	if ($out) {
		my $export = guide_distill_export_rows($synthetic);
		$export = [ @{$export}[ 0 .. $out_limit - 1 ] ]
			if $out_limit > 0 && $out_limit < @{$export};
		open(my $fh, '>', $out) or do {
			print STDERR "guide-learn-distill: cannot write $out: $!\n";
			return 2;
		};
		print $fh JSON::PP->new->canonical->pretty->encode($export);
		close $fh;
	}

	my $result = $chrono
		? guide_distill_compare_chrono($seeds, $synthetic,
			epochs => $epochs, dim => $dim,
			logistic_dim => $logistic_dim, logistic_epochs => $logistic_epochs,
			seed => $seed, holdout_frac => $holdout_frac)
		: guide_distill_compare($seeds, $synthetic,
			folds => $folds, epochs => $epochs, dim => $dim,
			logistic_dim => $logistic_dim, logistic_epochs => $logistic_epochs,
			seed => $seed);
	$result->{'source'} = $source;
	$result->{'generator'} = $generator;
	$result->{'synthetic_rows'} = scalar @{$synthetic};
	$result->{'model_notes'} = $model_notes;
	$result->{'generation'} = $generation_meta if ref $generation_meta eq 'HASH';
	$result->{'vocabulary'} = $vocab;
	$result->{'action_counts'} = $counts;
	$result->{'dropped_actions'} = $dropped;
	$result->{'min_action_rows'} = $min_action_rows;
	$result->{'volume'} = $volume if ref $volume eq 'HASH';

	if ($json) {
		print JSON::PP->new->canonical->encode($result), "\n";
		return 0;
	}
	print guide_distill_report_text($result, source => $source, generator => $generator);
	return 0;
}

exit(guide_distill_main(@ARGV)) unless caller;

1;
