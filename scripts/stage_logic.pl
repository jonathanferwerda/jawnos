#!/usr/bin/perl

# scripts/stage_logic.pl
#
# A bounded, dev-only Datalog specification of Stage's mode/level resolver.
# It is a proof tool, not a runtime: nothing in JawnOS loads it, and no
# SWI-Prolog is required. `--check` proves the specification against the
# compiled table in lib/JawnOS/Stage/Mode.pm; `--explain` prints a derivation.
#
# The decision this implements is docs/affect-roadmap.md "The Prolog / logic
# question" and docs/stage-roadmap.md 10.7: spec and proof only, never a
# runtime dependency in the manager, an engine or the light loop.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Scalar::Util qw(looks_like_number);
use JawnOS::Stage::Mode ();

my %BUILTIN = map { $_ => 1 } qw(eq ne lt le gt ge add sub min max isnum);
my $DEFAULT_BUDGET = 20_000;


sub main {
	my @argv = @_;
	my $budget = $DEFAULT_BUDGET;
	my $check = 0;
	my $explain;
	while (@argv) {
		my $arg = shift @argv;
		if ($arg eq '--check')   { $check = 1; next }
		if ($arg eq '--explain') { $explain = shift @argv; next }
		if ($arg eq '--budget')  { $budget = shift @argv; next }
		if ($arg eq '--help' || $arg eq '-h') { usage(); return 0 }
		print STDERR "stage_logic: unknown argument '$arg'\n";
		usage();
		return 2;
	}
	return run_check($budget) if $check;
	return run_explain($explain, $budget) if defined $explain;
	usage();
	return 2;
}

sub usage {
	print STDERR <<'END';
usage: perl scripts/stage_logic.pl --check [--budget N]
       perl scripts/stage_logic.pl --explain CASE [--budget N]

  --check       run the golden cases and compare with JawnOS::Stage::Mode
  --explain     print the derivation for one case (see --check output)
END
	return;
}

# ---------------------------------------------------------------------------
# The specification. Facts are ground; rules unify; `not` is stratified
# negation; builtins only constrain. Input facts are appended per case.
# ---------------------------------------------------------------------------
my $SPEC = <<'END';
% ---- the closed vocabulary, copied from lib/JawnOS/Stage/Mode.pm ----------
room_mode(movie).
room_mode(music).
room_mode(party).
content_mode(action).
content_mode(dialogue).
context_mode(night).
house_level(passive).
house_level(sound).
house_level(quiet).
house_level(mute).
house_level(silence).
room_base(movie, 30).
room_base(music, 35).
room_base(party, 40).
mode_offset(action, 8).
mode_offset(dialogue, 4).
night_cap(25).

% ---- inputs, defaults and the name the request is known by ----------------
scene(S) :- scene_in(S).
scene(movie) :- not scene_in(_).
house(L) :- house_in(L).
house(sound) :- not house_in(_).
requested(R) :- requested_in(R).
device_limit(M) :- device_max_in(M).
device_limit(100) :- not device_max_in(_).
effective_mode(R) :- requested(R).
effective_mode(S) :- not requested(_), scene(S).

% ---- validate the closed vocabulary before applying anything --------------
known_mode(M) :- room_mode(M).
known_mode(M) :- content_mode(M).
known_mode(M) :- context_mode(M).
error(unknown_mode, S) :- scene(S), not known_mode(S).
error(not_room_mode, S) :- scene(S), known_mode(S), not room_mode(S).
error(unknown_mode, R) :- requested(R), not known_mode(R).
error(not_content_mode, R) :- requested(R), known_mode(R), not content_mode(R).
error(unknown_house, L) :- house(L), not house_level(L).
base_number(V) :- base_volume_in(V), isnum(V).
error(base_volume_bad, V) :- base_volume_in(V), not base_number(V).
device_number(V) :- device_max_in(V), isnum(V).
error(device_max_bad, V) :- device_max_in(V), not device_number(V).

% ---- safety/policy is the highest layer; first match wins ----------------
stop(blocked, safety, silence, silence_context) :- context(silence).
stop(blocked, safety, house_level, house_silence) :-
    not context(silence), house(silence).
stop(blocked, safety, house_level, house_mute) :-
    not context(silence), not house(silence), house(mute).
stop(deferred, policy, call_active, call_deferred) :-
    not context(silence), not house(silence), not house(mute), context(call).

% ---- floor, content overlay, context cap, device ceiling ------------------
base(V) :- base_volume_in(V).
base(V) :- not base_volume_in(_), scene(S), room_base(S, V).
offset(R, O) :- requested(R), mode_offset(R, O).
offset(zero, 0) :- not requested(_).
summed(V) :- base(B), offset(_, O), add(B, O, V).
capped(V) :- summed(V), not context(night).
capped(C) :- summed(V), context(night), night_cap(C), gt(V, C).
capped(V) :- summed(V), context(night), night_cap(C), le(V, C).
final(M) :- capped(V), device_limit(M), gt(V, M), not stop(_,_,_,_), not error(_,_).
final(V) :- capped(V), device_limit(M), le(V, M), not stop(_,_,_,_), not error(_,_).

% ---- derivation steps, so the trace and --explain share one model ---------
trace_base(V) :- base(V).
trace_content(R, O, S) :- requested(R), offset(R, O), summed(S).
trace_night_changed(C) :- summed(V), context(night), night_cap(C), gt(V, C).
trace_night_same(C, V) :- summed(V), context(night), night_cap(C), le(V, C).
trace_device(M) :- capped(V), device_limit(M), gt(V, M).
END

# ---------------------------------------------------------------------------
# Reader: facts and rules, no cut, no eval, no terms beyond atoms/numbers.
# A variable is `X` (capitalised); `_` is anonymous and fresh per occurrence.
# ---------------------------------------------------------------------------
my $ANON = 0;

sub parse_program {
	my ($text) = @_;
	my $clean = join ' ', map { my $l = $_; $l =~ s/%[^\n]*//; $l } split /\n/, $text;
	$clean =~ s/\s+/ /g;
	my (@facts, @rules);
	for my $clause (split /\.\s*/, $clean) {
		next unless length $clause;
		my ($head_text, $body_text) = split /\s*:-\s*/, $clause, 2;
		my $head = parse_literal($head_text);
		if (!defined $body_text) {
			push @facts, [ $head->{'pred'}, @{ $head->{'args'} } ];
			next;
		}
		my @body;
		for my $chunk (split_top($body_text)) {
			$chunk =~ s/^\s+|\s+$//g;
			next unless length $chunk;
			my $neg = 0;
			if ($chunk =~ s/^not\s+//) { $neg = 1 }
			elsif ($chunk =~ s/^\\\+\s*//) { $neg = 1 }
			my $lit = parse_literal($chunk);
			if ($BUILTIN{ $lit->{'pred'} }) {
				die "stage_logic: builtin '$lit->{'pred'}' cannot be negated\n" if $neg;
				push @body, {
					'kind' => 'builtin',
					'name' => $lit->{'pred'},
					'args' => $lit->{'args'},
				};
			}
			else {
				push @body, {
					'kind' => $neg ? 'neg' : 'rel',
					'pred' => $lit->{'pred'},
					'args' => $lit->{'args'},
				};
			}
		}
		push @rules, {
			'text' => $clause,
			'head' => [ $head->{'pred'}, @{ $head->{'args'} } ],
			'body' => \@body,
		};
	}
	return { 'facts' => \@facts, 'rules' => \@rules };
}

sub parse_literal {
	my ($text) = @_;
	$text =~ s/^\s+|\s+$//g;
	die "stage_logic: empty literal\n" unless length $text;
	if ($text =~ /^([a-z][A-Za-z0-9_]*)\s*\((.*)\)$/s) {
		my ($pred, $args) = ($1, $2);
		return {
			'pred' => $pred,
			'args' => [ map { parse_term($_) } split_top($args) ],
		};
	}
	die "stage_logic: bad literal '$text'\n"
		unless $text =~ /^([a-z][A-Za-z0-9_]*)$/;
	return { 'pred' => $1, 'args' => [] };
}

sub split_top {
	my ($text) = @_;
	my @parts;
	my $depth = 0;
	my $start = 0;
	for my $i (0 .. length($text) - 1) {
		my $ch = substr($text, $i, 1);
		if    ($ch eq '(') { $depth++ }
		elsif ($ch eq ')') { $depth-- }
		elsif ($ch eq ',' && $depth == 0) {
			push @parts, substr($text, $start, $i - $start);
			$start = $i + 1;
		}
	}
	push @parts, substr($text, $start);
	return @parts;
}

sub parse_term {
	my ($text) = @_;
	$text =~ s/^\s+|\s+$//g;
	return '?_' . (++$ANON) if $text eq '_';
	return '?' . $text if $text =~ /^[A-Z][A-Za-z0-9_]*$/;
	return 0 + $text if $text =~ /^-?\d+$/;
	return $text if $text =~ /^[a-z][A-Za-z0-9_]*$/;
	die "stage_logic: bad term '$text'\n";
}

sub is_var {
	my ($term) = @_;
	return defined $term && !ref $term && $term =~ /^\?/;
}

sub fact_key {
	my ($pred, @args) = @_;
	return $pred . '(' . join(',', @args) . ')';
}

# ---------------------------------------------------------------------------
# Engine: ground facts, unification, stratified negation, a step budget.
# ---------------------------------------------------------------------------
sub new_engine {
	my ($budget) = @_;
	return {
		'facts'  => {},
		'prov'   => {},
		'budget' => $budget,
		'steps'  => 0,
		'rules'  => [],
	};
}

sub add_fact {
	my ($engine, $pred, @args) = @_;
	my $key = fact_key($pred, @args);
	return 0 if exists $engine->{'prov'}{$key};
	push @{ $engine->{'facts'}{$pred}{ scalar @args } }, [@args];
	$engine->{'prov'}{$key} = {
		'pred' => $pred,
		'args' => [@args],
		'fact' => 1,
	};
	return 1;
}

sub ground_eq {
	my ($a, $b) = @_;
	return 0 unless defined $a && defined $b;
	return $a == $b ? 1 : 0
		if looks_like_number($a) && looks_like_number($b);
	return "$a" eq "$b" ? 1 : 0;
}

sub bind_value {
	my ($term, $value, $sub) = @_;
	return undef unless defined $value;
	my %next = %{$sub};
	if (is_var($term)) {
		if (exists $next{$term}) {
			return ground_eq($next{$term}, $value) ? \%next : undef;
		}
		$next{$term} = $value;
		return \%next;
	}
	return ground_eq($term, $value) ? \%next : undef;
}

sub bound_value {
	my ($term, $sub) = @_;
	return (1, $term) unless is_var($term);
	return (0, undef) unless exists $sub->{$term};
	return (1, $sub->{$term});
}

sub unify_args {
	my ($terms, $values, $sub) = @_;
	my %next = %{$sub};
	for my $i (0 .. $#{$terms}) {
		my $term = $terms->[$i];
		my $value = $values->[$i];
		if (is_var($term)) {
			if (exists $next{$term}) {
				return undef unless ground_eq($next{$term}, $value);
			}
			else {
				$next{$term} = $value;
			}
		}
		elsif (!ground_eq($term, $value)) {
			return undef;
		}
	}
	return \%next;
}

sub charge {
	my ($engine) = @_;
	$engine->{'steps'}++;
	die "stage_logic: step budget exhausted after $engine->{'budget'} steps\n"
		if $engine->{'steps'} > $engine->{'budget'};
	return;
}

sub eval_builtin {
	my ($engine, $goal, $sub) = @_;
	charge($engine);
	my $name = $goal->{'name'};
	my @args = @{ $goal->{'args'} };
	my ($ok_a, $a) = bound_value($args[0], $sub);
	my ($ok_b, $b) = bound_value($args[1], $sub);

	if ($name eq 'eq') {
		return ($sub) unless $ok_a || $ok_b;
		return ground_eq($a, $b) ? ($sub) : () if $ok_a && $ok_b;
		my $next = bind_value($ok_a ? $args[1] : $args[0], $ok_a ? $a : $b, $sub);
		return $next ? ($next) : ();
	}
	if ($name eq 'ne') {
		return () unless $ok_a && $ok_b;
		return ground_eq($a, $b) ? () : ($sub);
	}
	if ($name eq 'isnum') {
		return () unless $ok_a;
		return looks_like_number($a) ? ($sub) : ();
	}
	if ($name =~ /^(?:lt|le|gt|ge)$/) {
		return () unless $ok_a && $ok_b;
		return () unless looks_like_number($a) && looks_like_number($b);
		return ($sub) if $name eq 'lt' && $a <  $b;
		return ($sub) if $name eq 'le' && $a <= $b;
		return ($sub) if $name eq 'gt' && $a >  $b;
		return ($sub) if $name eq 'ge' && $a >= $b;
		return ();
	}
	if ($name =~ /^(?:add|sub|min|max)$/) {
		return () unless $ok_a && $ok_b;
		return () unless looks_like_number($a) && looks_like_number($b);
		my $value =
			  $name eq 'add' ? $a + $b
			: $name eq 'sub' ? $a - $b
			: $name eq 'min' ? ($a < $b ? $a : $b)
			:                  ($a > $b ? $a : $b);
		my $next = bind_value($args[2], $value, $sub);
		return $next ? ($next) : ();
	}
	die "stage_logic: unknown builtin '$name'\n";
}

sub solutions {
	my ($engine, $goal, $sub) = @_;
	if ($goal->{'kind'} eq 'rel') {
		my @args = @{ $goal->{'args'} };
		my $bucket = $engine->{'facts'}{ $goal->{'pred'} }{ scalar @args } || [];
		my @out;
		for my $fact (@{$bucket}) {
			charge($engine);
			my $next = unify_args(\@args, $fact, $sub);
			push @out, $next if $next;
		}
		return @out;
	}
	if ($goal->{'kind'} eq 'neg') {
		my @hit = solutions($engine, {
			'kind' => 'rel',
			'pred' => $goal->{'pred'},
			'args' => $goal->{'args'},
		}, $sub);
		return @hit ? () : ($sub);
	}
	return eval_builtin($engine, $goal, $sub);
}

sub solve_body {
	my ($engine, $goals, $index, $sub) = @_;
	return ($sub) if $index >= @{$goals};
	my @out;
	for my $next (solutions($engine, $goals->[$index], $sub)) {
		push @out, solve_body($engine, $goals, $index + 1, $next);
	}
	return @out;
}

sub instantiate {
	my ($term, $sub) = @_;
	if (is_var($term)) {
		die "stage_logic: unbound variable $term in a derived head\n"
			unless exists $sub->{$term};
		return $sub->{$term};
	}
	return $term;
}

sub render_goal {
	my ($goal, $sub) = @_;
	my @args = map {
		is_var($_) ? (exists $sub->{$_} ? $sub->{$_} : '_') : $_
	} @{ $goal->{'args'} };
	my $name = $goal->{'kind'} eq 'builtin'
		? $goal->{'name'}
		: $goal->{'pred'};
	my $prefix = $goal->{'kind'} eq 'neg' ? 'not ' : '';
	return $prefix . $name . '(' . join(',', @args) . ')';
}

# A predicate's stratum rises above every predicate it negates. A positive
# cycle is fine; a negative one never settles, which the bounded relaxation
# reports instead of looping.
sub compute_strata {
	my ($parsed) = @_;
	my %stratum;
	for my $rule (@{ $parsed->{'rules'} }) {
		$stratum{ $rule->{'head'}[0] } = 0
			unless exists $stratum{ $rule->{'head'}[0] };
		for my $goal (@{ $rule->{'body'} }) {
			next unless $goal->{'kind'} eq 'rel' || $goal->{'kind'} eq 'neg';
			$stratum{ $goal->{'pred'} } = 0
				unless exists $stratum{ $goal->{'pred'} };
		}
	}
	for my $fact (@{ $parsed->{'facts'} }) {
		$stratum{ $fact->[0] } = 0 unless exists $stratum{ $fact->[0] };
	}
	my $limit = (keys %stratum) + 2;
	my $pass = 0;
	while (1) {
		my $changed = 0;
		for my $rule (@{ $parsed->{'rules'} }) {
			my $head = $rule->{'head'}[0];
			my $level = $stratum{$head};
			for my $goal (@{ $rule->{'body'} }) {
				next unless $goal->{'kind'} eq 'rel' || $goal->{'kind'} eq 'neg';
				my $need = $stratum{ $goal->{'pred'} }
					+ ($goal->{'kind'} eq 'neg' ? 1 : 0);
				if ($need > $level) { $level = $need; $changed = 1 }
			}
			$stratum{$head} = $level;
		}
		last unless $changed;
		die "stage_logic: program is not stratifiable (negative cycle)\n"
			if ++$pass > $limit;
	}
	return \%stratum;
}

sub evaluate {
	my ($engine, $parsed) = @_;
	my $strata = compute_strata($parsed);
	my $max = 0;
	for my $level (values %{$strata}) { $max = $level if $level > $max }
	for my $level (0 .. $max) {
		my @here = grep { $strata->{ $_->{'head'}[0] } == $level }
			@{ $parsed->{'rules'} };
		next unless @here;
		my $changed = 1;
		while ($changed) {
			$changed = 0;
			for my $rule (@here) {
				my ($pred, @head_args) = @{ $rule->{'head'} };
				for my $sub (solve_body($engine, $rule->{'body'}, 0, {})) {
					my @args = map { instantiate($_, $sub) } @head_args;
					my $key = fact_key($pred, @args);
					next if exists $engine->{'prov'}{$key};
					add_fact($engine, $pred, @args);
					my (@support, @checks);
					for my $goal (@{ $rule->{'body'} }) {
						if ($goal->{'kind'} eq 'rel') {
							my @a = map { instantiate($_, $sub) } @{ $goal->{'args'} };
							push @support, fact_key($goal->{'pred'}, @a);
						}
						else {
							push @checks, render_goal($goal, $sub);
						}
					}
					$engine->{'prov'}{$key} = {
						'pred'    => $pred,
						'args'    => [@args],
						'rule'    => $rule->{'text'},
						'support' => \@support,
						'checks'  => \@checks,
					};
					$changed = 1;
				}
			}
		}
	}
	return $engine;
}

sub all_facts {
	my ($engine, $pred, $arity) = @_;
	return @{ $engine->{'facts'}{$pred}{$arity} || [] };
}

sub explain_key {
	my ($engine, $key, $depth, $seen) = @_;
	return if $depth > 12;
	my $node = $engine->{'prov'}{$key} or return;
	print('  ' x $depth, $key, ($node->{'fact'} ? '  [input]' : ''), "\n");
	return if $node->{'fact'};
	return if $seen->{$key}++;
	for my $child (@{ $node->{'support'} || [] }) {
		explain_key($engine, $child, $depth + 1, $seen);
	}
	for my $check (@{ $node->{'checks'} || [] }) {
		print('  ' x ($depth + 1), "check: $check\n");
	}
	return;
}

# ---------------------------------------------------------------------------
# Golden cases. Inputs use the resolver's own names for context keys.
# ---------------------------------------------------------------------------
my @CASES = (
	{ 'name' => 'default movie 30',       'input' => {} },
	{ 'name' => 'movie+action 38',        'input' => { 'requested' => 'action' } },
	{ 'name' => 'movie+action+night 25',  'input' => { 'requested' => 'action', 'context' => ['late_night'] } },
	{ 'name' => 'party+night 25',         'input' => { 'scene' => 'party', 'context' => ['late_night'] } },
	{ 'name' => 'dialogue 34',            'input' => { 'requested' => 'dialogue' } },
	{ 'name' => 'silence blocked',        'input' => { 'requested' => 'action', 'context' => ['silence'] } },
	{ 'name' => 'mute blocked',           'input' => { 'house' => 'mute' } },
	{ 'name' => 'call deferred',          'input' => { 'requested' => 'action', 'context' => ['call_active'] } },
	{ 'name' => 'unknown mode error',     'input' => { 'scene' => 'disco' } },
	{ 'name' => 'device cap 35',          'input' => { 'requested' => 'action', 'device_max' => 35 } },
	{ 'name' => 'base override',          'input' => { 'requested' => 'action', 'base_volume' => 22 } },
);

my %CONTEXT_ATOM = (
	'late_night'  => 'night',
	'call_active' => 'call',
	'silence'     => 'silence',
	'guests'      => 'guests',
);

my %ERROR_TEXT = (
	'unknown_mode'    => sub { return "unknown mode '$_[0]'" },
	'not_room_mode'   => sub { return "mode '$_[0]' is not a room mode" },
	'not_content_mode'=> sub { return "mode '$_[0]' is not a content mode" },
	'unknown_house'   => sub { return "unknown house level '$_[0]'" },
	'base_volume_bad' => sub { return 'base_volume must be a number' },
	'device_max_bad'  => sub { return 'device_max must be a number' },
);

my %STOP_TEXT = (
	'silence_context' => 'house silenced; blocked',
	'house_silence'   => 'house level silence; blocked',
	'house_mute'      => 'house level mute; media blocked',
	'call_deferred'   => 'call active; deferred',
);

sub input_facts {
	my ($input) = @_;
	my @facts;
	push @facts, [ 'scene_in',       $input->{'scene'} ]         if defined $input->{'scene'};
	push @facts, [ 'requested_in',   $input->{'requested'} ]     if defined $input->{'requested'};
	push @facts, [ 'house_in',       $input->{'house'} ]         if defined $input->{'house'};
	push @facts, [ 'base_volume_in', $input->{'base_volume'} ]   if defined $input->{'base_volume'};
	push @facts, [ 'device_max_in',  $input->{'device_max'} ]    if defined $input->{'device_max'};
	for my $key (@{ $input->{'context'} || [] }) {
		my $atom = $CONTEXT_ATOM{$key} // $key;
		push @facts, [ 'context', $atom ];
	}
	return @facts;
}

sub resolve_logic {
	my ($input, $budget) = @_;
	my $parsed = parse_program($SPEC);
	push @{ $parsed->{'facts'} }, input_facts($input);
	my $engine = new_engine($budget);
	for my $fact (@{ $parsed->{'facts'} }) {
		add_fact($engine, @{$fact});
	}
	evaluate($engine, $parsed);
	return outcome($engine);
}

sub outcome {
	my ($engine) = @_;
	my ($mode) = map { $_->[0] } all_facts($engine, 'effective_mode', 1);
	my @errors = sort { $a->[0] cmp $b->[0] || $a->[1] cmp $b->[1] }
		all_facts($engine, 'error', 2);
	my @stops  = all_facts($engine, 'stop', 4);
	my @finals = all_facts($engine, 'final', 1);

	my %out = (
		'ok'       => 1,
		'mode'     => $mode,
		'volume'   => undef,
		'blocked'  => 0,
		'deferred' => 0,
		'error'    => undef,
		'layer'    => undef,
		'source'   => undef,
		'trace'    => '',
		'engine'   => $engine,
		'key'      => undef,
	);

	if (@errors) {
		my ($kind, $detail) = @{ $errors[0] };
		my $text = $ERROR_TEXT{$kind} ? $ERROR_TEXT{$kind}->($detail) : "$kind '$detail'";
		@out{'ok', 'error', 'trace'} = (0, $text, $text);
		$out{'key'} = fact_key('error', $kind, $detail);
	}
	elsif (@stops) {
		my ($status, $layer, $source, $code) = @{ $stops[0] };
		my $text = $STOP_TEXT{$code} // $code;
		$out{'blocked'}  = $status eq 'blocked'  ? 1 : 0;
		$out{'deferred'} = $status eq 'deferred' ? 1 : 0;
		$out{'layer'} = $layer;
		$out{'source'} = $source;
		$out{'trace'} = $text;
		$out{'key'} = fact_key('stop', $status, $layer, $source, $code);
	}
	elsif (@finals) {
		$out{'volume'} = $finals[0][0];
		$out{'trace'} = render_trace($engine, $finals[0][0]);
		$out{'key'} = fact_key('final', $finals[0][0]);
	}
	else {
		@out{'ok', 'error', 'trace'} = (0, 'no derivation', 'no derivation');
	}
	return \%out;
}

sub render_trace {
	my ($engine, $final) = @_;
	my @trace;
	my ($base_row) = all_facts($engine, 'base', 1);
	my $base = $base_row ? $base_row->[0] : undef;
	my ($content) = all_facts($engine, 'trace_content', 3);
	if ($content && defined $base) {
		my ($mode, $offset, $sum) = @{$content};
		push @trace, "base $base + $mode $offset = $sum";
	}
	elsif (defined $base) {
		push @trace, "base $base";
	}
	my ($changed) = all_facts($engine, 'trace_night_changed', 1);
	my ($same)    = all_facts($engine, 'trace_night_same', 2);
	if ($changed) {
		my $cap = $changed->[0];
		push @trace, "night cap $cap => $cap";
	}
	elsif ($same) {
		my ($cap, $volume) = @{$same};
		push @trace, "night cap $cap (no change) => $volume";
	}
	my ($device) = all_facts($engine, 'trace_device', 1);
	if ($device) {
		my $cap = $device->[0];
		push @trace, "device cap $cap => $cap";
	}
	return join('; ', @trace);
}

sub resolver_options {
	my ($input) = @_;
	my %opts;
	$opts{'scene_mode'}   = $input->{'scene'}        if defined $input->{'scene'};
	$opts{'requested'}    = $input->{'requested'}    if defined $input->{'requested'};
	$opts{'house_level'}  = $input->{'house'}        if defined $input->{'house'};
	$opts{'base_volume'}  = $input->{'base_volume'}  if defined $input->{'base_volume'};
	$opts{'device_max'}   = $input->{'device_max'}   if defined $input->{'device_max'};
	my %context;
	$context{$_} = 1 for @{ $input->{'context'} || [] };
	$opts{'context'} = \%context;
	return \%opts;
}

sub compare {
	my ($resolver, $logic) = @_;
	my @diff;
	my $r_ok = $resolver->{'ok'} ? 1 : 0;
	my $l_ok = $logic->{'ok'}    ? 1 : 0;
	push @diff, "ok: resolver=$r_ok logic=$l_ok" if $r_ok != $l_ok;

	my $r_mode = defined $resolver->{'mode'} ? "$resolver->{'mode'}" : '<undef>';
	my $l_mode = defined $logic->{'mode'}    ? "$logic->{'mode'}"    : '<undef>';
	push @diff, "mode: resolver=$r_mode logic=$l_mode" if $r_mode ne $l_mode;

	my ($rv, $lv) = ($resolver->{'volume'}, $logic->{'volume'});
	if (defined $rv != defined $lv) {
		push @diff, 'volume: resolver=' . (defined $rv ? $rv : '<undef>')
			. ' logic=' . (defined $lv ? $lv : '<undef>');
	}
	elsif (defined $rv && $rv != $lv) {
		push @diff, "volume: resolver=$rv logic=$lv";
	}

	for my $flag (qw(blocked deferred)) {
		my $r = $resolver->{$flag} ? 1 : 0;
		my $l = $logic->{$flag}    ? 1 : 0;
		push @diff, "$flag: resolver=$r logic=$l" if $r != $l;
	}

	my $r_error = defined $resolver->{'error'} ? "$resolver->{'error'}" : '';
	my $l_error = defined $logic->{'error'}    ? "$logic->{'error'}"    : '';
	push @diff, "error: resolver=[$r_error] logic=[$l_error]" if $r_error ne $l_error;

	if ($resolver->{'blocked'} || $resolver->{'deferred'}) {
		my $reason = $resolver->{'reasons'}[0] || {};
		my $r_layer  = $reason->{'layer'}  // '';
		my $r_source = $reason->{'source'} // '';
		my $l_layer  = $logic->{'layer'}    // '';
		my $l_source = $logic->{'source'}   // '';
		push @diff, "layer: resolver=$r_layer logic=$l_layer"
			if $r_layer ne $l_layer;
		push @diff, "source: resolver=$r_source logic=$l_source"
			if $r_source ne $l_source;
	}

	my $r_trace = join('; ', @{ $resolver->{'trace'} || [] });
	my $l_trace = defined $logic->{'trace'} ? $logic->{'trace'} : '';
	push @diff, "trace: resolver=[$r_trace] logic=[$l_trace]"
		if $r_trace ne $l_trace;

	return @diff;
}

sub summarize {
	my ($logic) = @_;
	return "blocked ($logic->{'source'})"  if $logic->{'blocked'};
	return "deferred ($logic->{'source'})" if $logic->{'deferred'};
	return "error $logic->{'error'}"        unless $logic->{'ok'};
	return "mode=$logic->{'mode'} volume=$logic->{'volume'} trace=[$logic->{'trace'}]";
}

sub run_check {
	my ($budget) = @_;
	my $failures = 0;
	for my $case (@CASES) {
		my $resolver = JawnOS::Stage::Mode::stage_mode_resolve(
			resolver_options($case->{'input'})
		);
		my $logic = eval { resolve_logic($case->{'input'}, $budget) };
		if (!$logic) {
			my $error = $@ || 'unknown error';
			$error =~ s/\s+$//;
			print "FAIL $case->{'name'}\n  logic died: $error\n";
			$failures++;
			next;
		}
		my @diff = compare($resolver, $logic);
		if (@diff) {
			print "FAIL $case->{'name'}\n";
			print "  $_\n" for @diff;
			$failures++;
		}
		else {
			printf "ok   %-22s %s\n", $case->{'name'}, summarize($logic);
		}
	}
	if ($failures) {
		print "\n$failures of " . scalar(@CASES)
			. " case(s) disagree with JawnOS::Stage::Mode\n";
		return 1;
	}
	print "\nall " . scalar(@CASES)
		. " cases agree with JawnOS::Stage::Mode\n";
	return 0;
}

sub run_explain {
	my ($name, $budget) = @_;
	my ($case) = grep {
		defined $name
			&& ($_->{'name'} eq $name || index($_->{'name'}, $name) >= 0)
	} @CASES;
	if (!$case) {
		print STDERR "stage_logic: no case matching '" . ($name // '') . "'\n";
		print STDERR 'cases: ' . join(', ', map { $_->{'name'} } @CASES) . "\n";
		return 2;
	}

	my @facts = input_facts($case->{'input'});
	print "case: $case->{'name'}\n";
	print 'input: ',
		(@facts ? join(', ', map { fact_key(@{$_}) } @facts) : '(defaults only)'),
		"\n";

	my $logic = eval { resolve_logic($case->{'input'}, $budget) };
	if (!$logic) {
		my $error = $@ || 'unknown error';
		$error =~ s/\s+$//;
		print STDERR "stage_logic: $error\n";
		return 2;
	}
	print 'outcome: ', summarize($logic), "\n\n";
	print "derivation:\n";
	if (defined $logic->{'key'}) {
		explain_key($logic->{'engine'}, $logic->{'key'}, 1, {});
	}
	else {
		print "  (no derivation)\n";
	}
	return 0;
}

exit main(@ARGV);
