package subs;

# A small, bounded, stratified Datalog evaluator over closed terms.
#
# The reader is the jawncode reader (CapabilityLang.pm): the same tokenizer and
# parser that already understand `(fact ...)`-shaped lists, strings, numbers,
# keywords and booleans. This file never eval's rule or expression text. A rule
# is data (a head term plus body goals); evaluation is a join over ground facts.
#
# The shape is deliberately not Prolog: no cut, no backtracking, no unbound
# search outside a rule body, no function symbols. Negation is stratified and
# may only read a lower stratum, so a program is evaluated in strongly-connected
# components taken dependency-first. Recursion inside a component is a plain
# fixpoint. Two hard budgets - steps and facts - fail closed, so a pathological
# fact set cannot spin a worker.
#
#   (fact (mean_low jon 2026-12-08))
#   (rule (flat ?p ?d) (mean_low ?p ?d))
#   (rule (suggest_rest ?p ?d) (flat ?p ?d) (demanding ?d)
#                               (not (rest_logged ?p ?d)))
#
# Builtins are filters, never facts:
#   (not (pred ...))              stratified negation (lower stratum only)
#   (lt a b) (le a b) (gt a b)    compare bound variables/constants; numeric if
#   (ge a b) (eq a b) (ne a b)    both look numeric, otherwise string compare
#   (within a b N)                true when b-a is in [0, N] (the only arithmetic)
use strict;

# A Domain Loader name is lazy: `defined &subs::x` never triggers AUTOLOAD,
# so it reads false in a fresh worker until the module happens to load. Ask the
# Loader map (subs::provides) when the Loader is loaded; in a bare harness with
# no Loader fall back to the symbol table.
my $_subs_provides = sub {
	my ($name) = @_;
	return subs::provides($name) ? 1 : 0 if defined &subs::provides;
	no strict "refs";
	return defined &{"subs::$name"} ? 1 : 0;
};
use warnings;

my $DEFAULT_MAX_STEPS = 50_000;
my $DEFAULT_MAX_FACTS = 20_000;

# ---- reader ---------------------------------------------------------------

# The jawncode reader is loaded lazily so `perl -c` (which does not run this
# statement) and a test that requires this file directly both work. In the app
# the Loader's AUTOLOAD would find it anyway.
sub _datalog_reader {
	return \&subs::capability_lang_read if $_subs_provides->('capability_lang_read');
	eval { require JawnOS::Domain::CapabilityLang; 1 };
	return defined &subs::capability_lang_read ? \&subs::capability_lang_read : undef;
}

sub _datalog_fail {
	my ($reason, $node) = @_;
	my %out = ( ok => 0, error => $reason );
	$out{detail} = $node->{pos} if ref $node eq 'HASH' && defined $node->{pos};
	return \%out;
}

# A scalar node becomes a Perl value. A symbol beginning with `?` stays a
# variable (its name includes the `?`); a keyword becomes ":name"; a boolean
# becomes 1/0. A list here is a function term, which this language refuses.
sub _datalog_scalar_node {
	my ($node, $allow_vars) = @_;
	return (0, _datalog_fail('function_term', $node)) unless ref $node eq 'HASH';
	my $k = $node->{k} // '';
	if ($k eq 'sym') {
		my $v = $node->{v} // '';
		if ($v =~ /^\?/) {
			return (0, _datalog_fail('variable_in_fact', $node)) unless $allow_vars;
			return (1, $v);
		}
		return (1, $v);
	}
	return (1, $node->{v}) if $k eq 'str' || $k eq 'num' || $k eq 'bool';
	return (1, ':' . $node->{v}) if $k eq 'kw';
	return (0, _datalog_fail('function_term', $node));
}

# A list node becomes a flat term: [pred, arg, ...]. Nested lists are refused.
sub _datalog_term_node {
	my ($node, $allow_vars) = @_;
	return (0, _datalog_fail('malformed_term', $node))
		unless ref $node eq 'HASH' && ($node->{k} // '') eq 'list' && @{ $node->{v} };
	my $head = $node->{v}[0];
	return (0, _datalog_fail('malformed_term', $node))
		unless ref $head eq 'HASH' && ($head->{k} // '') eq 'sym'
			&& defined $head->{v} && length $head->{v} && $head->{v} !~ /^\?/;
	my @term = ($head->{v});
	for my $i (1 .. $#{ $node->{v} }) {
		my ($ok, $value) = _datalog_scalar_node($node->{v}[$i], $allow_vars);
		return (0, $value) unless $ok;
		push @term, $value;
	}
	return (1, \@term);
}

# One body goal. `not` wraps exactly one atom; the comparison/within builtins
# take scalars; anything else is a positive atom.
sub _datalog_goal_node {
	my ($node) = @_;
	return _datalog_fail('malformed_goal', $node)
		unless ref $node eq 'HASH' && ($node->{k} // '') eq 'list' && @{ $node->{v} };
	my $head = $node->{v}[0];
	return _datalog_fail('malformed_goal', $node)
		unless ref $head eq 'HASH' && ($head->{k} // '') eq 'sym';
	my $name = $head->{v} // '';
	if ($name eq 'not') {
		return _datalog_fail('malformed_not', $node) unless @{ $node->{v} } == 2;
		my ($ok, $inner) = _datalog_term_node($node->{v}[1], 1);
		return $inner unless $ok;
		return { ok => 1, goal => [ 'not', $inner ] };
	}
	if ($name =~ /^(?:lt|le|gt|ge|eq|ne)$/) {
		return _datalog_fail('bad_builtin', $node) unless @{ $node->{v} } == 3;
		my @args;
		for my $i (1 .. 2) {
			my ($ok, $value) = _datalog_scalar_node($node->{v}[$i], 1);
			return $value unless $ok;
			push @args, $value;
		}
		return { ok => 1, goal => [ $name, @args ] };
	}
	if ($name eq 'within') {
		return _datalog_fail('bad_builtin', $node) unless @{ $node->{v} } == 4;
		my @args;
		for my $i (1 .. 3) {
			my ($ok, $value) = _datalog_scalar_node($node->{v}[$i], 1);
			return $value unless $ok;
			push @args, $value;
		}
		return { ok => 1, goal => [ 'within', @args ] };
	}
	my ($ok, $term) = _datalog_term_node($node, 1);
	return $term unless $ok;
	return { ok => 1, goal => $term };
}

sub _datalog_rule_node {
	my ($form) = @_;
	my $items = $form->{v} || [];
	return _datalog_fail('malformed_rule', $form) unless @$items >= 3;
	my ($ok, $head) = _datalog_term_node($items->[1], 1);
	return $head unless $ok;
	my @body;
	for my $i (2 .. $#$items) {
		my $goal = _datalog_goal_node($items->[$i]);
		return $goal unless $goal->{ok};
		push @body, $goal->{goal};
	}
	return { ok => 1, rule => { head => $head, body => \@body } };
}

# Read a program source into facts and rules.
sub datalog_read {
	my ($source) = @_;
	my $reader = _datalog_reader();
	return { ok => 0, error => 'reader_missing' } unless $reader;
	my $parsed = $reader->(defined $source ? $source : '');
	return { ok => 0, error => 'read_error', detail => $parsed }
		unless ref $parsed eq 'HASH' && $parsed->{ok};
	my (@facts, @rules);
	for my $form ( @{ $parsed->{forms} || [] } ) {
		return _datalog_fail('unknown_top_level', $form)
			unless ref $form eq 'HASH' && ($form->{k} // '') eq 'list';
		my $name = &subs::_cap_lang_head($form);
		if ($name eq 'fact') {
			return _datalog_fail('malformed_fact', $form) unless @{ $form->{v} } == 2;
			my ($ok, $term) = _datalog_term_node($form->{v}[1], 0);
			return $term unless $ok;
			push @facts, $term;
		}
		elsif ($name eq 'rule') {
			my $rule = _datalog_rule_node($form);
			return $rule unless $rule->{ok};
			push @rules, $rule->{rule};
		}
		else {
			return _datalog_fail('unknown_top_level', $form);
		}
	}
	return { ok => 1, facts => \@facts, rules => \@rules };
}

# ---- canonical values -----------------------------------------------------

# A value's canonical key. Numbers and strings are kept apart; the length
# prefix means a two-argument term cannot collide with a differently split one.
sub _datalog_skey {
	my ($value) = @_;
	return 'u' unless defined $value;
	return 'r' . ref($value) if ref $value;
	my $s = "$value";
	return 'n' . sprintf('%.17g', 0 + $value) if $s =~ /^-?\d+(?:\.\d+)?$/;
	return 's' . length($s) . ':' . $s;
}

sub _datalog_key {
	my ($term) = @_;
	return join("\x1f", map { _datalog_skey($_) } @{ $term || [] });
}

sub _datalog_looks_number {
	my ($value) = @_;
	return 0 if !defined $value || ref $value;
	return "$value" =~ /^-?\d+(?:\.\d+)?$/ ? 1 : 0;
}

sub _datalog_cmp {
	my ($a, $b) = @_;
	if (_datalog_looks_number($a) && _datalog_looks_number($b)) {
		return (0 + $a) <=> (0 + $b);
	}
	return "$a" cmp "$b";
}

sub _datalog_int {
	my ($value, $default) = @_;
	return $default unless defined $value && !ref $value && "$value" =~ /^\d+$/;
	return 0 + $value;
}

sub _datalog_is_builtin {
	my ($name) = @_;
	return ($name // '') =~ /^(?:lt|le|gt|ge|eq|ne|within)$/ ? 1 : 0;
}

# ---- matching -------------------------------------------------------------

# Match a term pattern (variables as '?name') against a ground fact under an
# environment; returns a new environment or undef.
sub _datalog_match {
	my ($pattern, $fact, $env) = @_;
	return undef unless ref $fact eq 'ARRAY' && @$fact;
	return undef unless ($pattern->[0] // '') eq ($fact->[0] // '');
	return undef unless @$pattern == @$fact;
	my %next = %$env;
	for my $i (1 .. $#$pattern) {
		my $p = $pattern->[$i];
		my $v = $fact->[$i];
		if (defined $p && !ref $p && $p =~ /^\?/) {
			if (exists $next{$p}) {
				return undef unless _datalog_skey($next{$p}) eq _datalog_skey($v);
			}
			else {
				$next{$p} = $v;
			}
		}
		else {
			return undef unless _datalog_skey($p) eq _datalog_skey($v);
		}
	}
	return \%next;
}

sub _datalog_instantiate {
	my ($term, $env) = @_;
	my @out = ($term->[0]);
	for my $i (1 .. $#$term) {
		my $arg = $term->[$i];
		if (defined $arg && !ref $arg && $arg =~ /^\?/) {
			return undef unless exists $env->{$arg};
			push @out, $env->{$arg};
		}
		else {
			push @out, $arg;
		}
	}
	return \@out;
}

sub _datalog_resolve {
	my ($value, $env) = @_;
	return $value unless defined $value && !ref $value && $value =~ /^\?/;
	return exists $env->{$value} ? $env->{$value} : undef;
}

sub _datalog_builtin_ok {
	my ($goal, $env) = @_;
	my $op = $goal->[0];
	my @arg = map { _datalog_resolve($_, $env) } @$goal[1 .. $#$goal];
	return 0 if grep { !defined } @arg;
	if ($op eq 'within') {
		my ($a, $b, $n) = @arg;
		return 0 unless _datalog_looks_number($a)
			&& _datalog_looks_number($b) && _datalog_looks_number($n);
		my $span = (0 + $b) - (0 + $a);
		return ($span >= 0 && $span <= (0 + $n)) ? 1 : 0;
	}
	my $cmp = _datalog_cmp($arg[0], $arg[1]);
	return $cmp < 0  ? 1 : 0 if $op eq 'lt';
	return $cmp <= 0 ? 1 : 0 if $op eq 'le';
	return $cmp > 0  ? 1 : 0 if $op eq 'gt';
	return $cmp >= 0 ? 1 : 0 if $op eq 'ge';
	return $cmp == 0 ? 1 : 0 if $op eq 'eq';
	return $cmp != 0 ? 1 : 0 if $op eq 'ne';
	return 0;
}

# ---- stratification -------------------------------------------------------

# Tarjan's strongly-connected components over the dependency graph
# head-predicate -> body-predicate. Deterministic: predicates are visited in
# sorted order and each component is returned in pop order.
sub _datalog_scc {
	my ($preds, $deps) = @_;
	my ($index, @stack, %on, %idx, %low, @comps);
	$index = 0;
	my $strong;
	$strong = sub {
		my ($v) = @_;
		$idx{$v} = $low{$v} = $index++;
		push @stack, $v;
		$on{$v} = 1;
		for my $w ( sort keys %{ $deps->{$v} || {} } ) {
			next unless $preds->{$w};
			if (!exists $idx{$w}) {
				$strong->($w);
				$low{$v} = $low{$w} if $low{$w} < $low{$v};
			}
			elsif ($on{$w}) {
				$low{$v} = $idx{$w} if $idx{$w} < $low{$v};
			}
		}
		if ($low{$v} == $idx{$v}) {
			my @comp;
			while (1) {
				my $w = pop @stack;
				$on{$w} = 0;
				push @comp, $w;
				last if $w eq $v;
			}
			push @comps, \@comp;
		}
	};
	$strong->($_) for grep { !exists $idx{$_} } sort keys %$preds;
	return @comps;
}

sub _datalog_comp_key {
	my ($comp) = @_;
	return join(',', sort @$comp);
}

# ---- evaluation -----------------------------------------------------------

sub datalog_eval {
	my ($program, $edb, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $prog = ref $program ? $program : datalog_read($program);
	return { ok => 0, error => 'bad_program' }
		unless ref $prog eq 'HASH';
	return { ok => 0, error => $prog->{error} // 'bad_program', detail => $prog->{detail} }
		unless $prog->{ok};
	$edb = [] unless defined $edb;
	return { ok => 0, error => 'bad_edb' } unless ref $edb eq 'ARRAY';

	my $max_steps = _datalog_int($opts->{max_steps}, $DEFAULT_MAX_STEPS);
	my $max_facts = _datalog_int($opts->{max_facts}, $DEFAULT_MAX_FACTS);

	my (%fact, %initial, %by_pred, %prov, %idx);
	my $fact_count = 0;
	my $steps      = 0;
	my $budget     = '';

	my $add_fact = sub {
		my ($term, $is_initial, $proof) = @_;
		my $key = _datalog_key($term);
		return 0 if exists $fact{$key};
		if ($fact_count >= $max_facts) {
			$budget = 'fact_budget';
			return 0;
		}
		$fact{$key} = $term;
		my $pred = $term->[0];
		$by_pred{$pred} ||= [];
		push @{ $by_pred{$pred} }, $term;
		for my $i (1 .. $#$term) {
			my $sk = _datalog_skey($term->[$i]);
			$idx{$pred}{$i}{$sk} ||= [];
			push @{ $idx{$pred}{$i}{$sk} }, $term;
		}
		$initial{$key} = 1 if $is_initial;
		$prov{$key}   = $proof if $proof;
		$fact_count++;
		return 1;
	};

	# The join index: per predicate and argument position, the facts carrying a
	# canonical value. A positive atom with any bound argument scans the smallest
	# such bucket, narrowed first by the other bound positions, and lets the
	# matcher bind the rest; an atom whose arguments are all unbound scans the
	# predicate's full bucket. Narrowing by the index keeps a recursive self-join
	# from considering candidates that a bound equality already rules out.
	my $candidates = sub {
		my ($goal, $env) = @_;
		my $positions = $idx{ $goal->[0] } || {};
		my @bound;
		for my $i (1 .. $#$goal) {
			my $arg = $goal->[$i];
			my $value;
			if (defined $arg && !ref $arg && $arg =~ /^\?/) {
				next unless exists $env->{$arg};
				$value = $env->{$arg};
			}
			else {
				$value = $arg;
			}
			my $sk = _datalog_skey($value);
			my $bucket = $positions->{$i}{$sk} || [];
			return [] unless @$bucket;
			push @bound, [ $i, $sk, $bucket ];
		}
		return $by_pred{ $goal->[0] } || [] unless @bound;
		my $small = 0;
		for my $j (1 .. $#bound) {
			$small = $j if @{ $bound[$j][2] } < @{ $bound[$small][2] };
		}
		my ($scan) = splice(@bound, $small, 1);
		return $scan->[2] unless @bound;
		my @out;
		FACT: for my $f ( @{ $scan->[2] } ) {
			for my $b (@bound) {
				next FACT unless _datalog_skey($f->[ $b->[0] ]) eq $b->[1];
			}
			push @out, $f;
		}
		return \@out;
	};

	for my $term ( @{ $prog->{facts} || [] } ) {
		$add_fact->($term, 1, undef);
	}
	for my $term (@$edb) {
		return { ok => 0, error => 'bad_edb' }
			unless ref $term eq 'ARRAY' && @$term;
		my $bad = (ref $term->[0] || !defined $term->[0] || $term->[0] =~ /^\?/) ? 1 : 0;
		for my $i (1 .. $#$term) {
			my $v = $term->[$i];
			$bad = 1 if ref $v || !defined $v || $v =~ /^\?/;
		}
		return { ok => 0, error => 'bad_edb' } if $bad;
		$add_fact->($term, 1, undef);
	}
	return { ok => 0, error => $budget } if $budget;

	my @rules = @{ $prog->{rules} || [] };
	my (%preds, %deps, %negdeps);
	for my $rule (@rules) {
		my $head = $rule->{head}[0];
		$preds{$head} = 1;
		$deps{$head} ||= {};
		for my $goal ( @{ $rule->{body} } ) {
			if (($goal->[0] // '') eq 'not' && ref $goal->[1] eq 'ARRAY') {
				my $body = $goal->[1][0];
				$preds{$body} = 1;
				$deps{$head}{$body} = 1;
				$negdeps{$head}{$body} = 1;
			}
			elsif (_datalog_is_builtin($goal->[0])) {
				next;
			}
			else {
				my $body = $goal->[0];
				$preds{$body} = 1;
				$deps{$head}{$body} = 1;
			}
		}
	}

	my @comps = _datalog_scc(\%preds, \%deps);
	my %comp_of;
	for my $ci (0 .. $#comps) {
		$comp_of{$_} = $ci for @{ $comps[$ci] };
	}
	for my $head ( keys %negdeps ) {
		for my $body ( keys %{ $negdeps{$head} } ) {
			return {
				ok => 0, error => 'unstratified_negation',
				detail => "$head depends negatively on $body in one component",
			} if ($comp_of{$head} // -1) == ($comp_of{$body} // -2);
		}
	}

	# A component is ready once every component it depends on is done, so a
	# negation always reads a fully evaluated lower stratum.
	my %cdeps;
	for my $head ( keys %deps ) {
		for my $body ( keys %{ $deps{$head} } ) {
			my ($ch, $cb) = ($comp_of{$head}, $comp_of{$body});
			next if !defined $ch || !defined $cb || $ch == $cb;
			$cdeps{$ch}{$cb} = 1;
		}
	}
	my (@order, %done);
	while (@order < @comps) {
		my @ready = grep {
			my $ci = $_;
			!$done{$ci} && !grep { !$done{$_} } keys %{ $cdeps{$ci} || {} };
		} 0 .. $#comps;
		return { ok => 0, error => 'cycle_in_strata' } unless @ready;
		@ready = sort { _datalog_comp_key($comps[$a]) cmp _datalog_comp_key($comps[$b]) } @ready;
		my $ci = shift @ready;
		push @order, $ci;
		$done{$ci} = 1;
	}

	for my $ci (@order) {
		my %in_comp = map { $_ => 1 } @{ $comps[$ci] };
		my @crules  = grep { $in_comp{ $rules[$_]{head}[0] } } 0 .. $#rules;
		next unless @crules;
		my $changed = 1;
		while ($changed) {
			$changed = 0;
			for my $ri (@crules) {
				my $rule = $rules[$ri];
				my @envs = ({});
				for my $goal ( @{ $rule->{body} } ) {
					my @next;
					if (($goal->[0] // '') eq 'not' && ref $goal->[1] eq 'ARRAY') {
						my $inner   = $goal->[1];
						my $bucket  = $by_pred{ $inner->[0] } || [];
						for my $env (@envs) {
							my $matched = 0;
							for my $f (@$bucket) {
								$steps++;
								return { ok => 0, error => 'step_budget' } if $steps > $max_steps;
								if (_datalog_match($inner, $f, $env)) {
									$matched = 1;
									last;
								}
							}
							push @next, $env unless $matched;
						}
					}
					elsif (_datalog_is_builtin($goal->[0])) {
						for my $env (@envs) {
							$steps++;
							return { ok => 0, error => 'step_budget' } if $steps > $max_steps;
							push @next, $env if _datalog_builtin_ok($goal, $env);
						}
					}
					else {
						for my $env (@envs) {
							my $bucket = $candidates->($goal, $env);
							for my $f (@$bucket) {
								$steps++;
								return { ok => 0, error => 'step_budget' } if $steps > $max_steps;
								my $bound = _datalog_match($goal, $f, $env);
								push @next, $bound if $bound;
							}
						}
					}
					@envs = @next;
					last unless @envs;
				}
				my (@pending, %pending_key);
				for my $env (@envs) {
					my $head = _datalog_instantiate($rule->{head}, $env);
					next unless $head;
					my $key = _datalog_key($head);
					next if exists $fact{$key} || $pending_key{$key}++;
					push @pending, [ $head, $env ];
				}
				for my $item (@pending) {
					my ($head, $env) = @$item;
					my @body;
					for my $goal ( @{ $rule->{body} } ) {
						next if ($goal->[0] // '') eq 'not' && ref $goal->[1] eq 'ARRAY';
						next if _datalog_is_builtin($goal->[0]);
						my $ground = _datalog_instantiate($goal, $env);
						push @body, $ground if $ground;
					}
					my $added = $add_fact->($head, 0, {
						head => $head, rule => $ri, body => \@body,
					});
					return { ok => 0, error => $budget } if $budget;
					$changed = 1 if $added;
				}
			}
		}
	}

	my @all     = values %fact;
	my @derived = grep { !$initial{ _datalog_key($_) } } @all;
	my %by_pred_sorted;
	for my $pred ( keys %by_pred ) {
		$by_pred_sorted{$pred} = [
			sort { _datalog_key($a) cmp _datalog_key($b) } @{ $by_pred{$pred} }
		];
	}
	return {
		ok         => 1,
		facts      => [ sort { _datalog_key($a) cmp _datalog_key($b) } @all ],
		derived    => [ sort { _datalog_key($a) cmp _datalog_key($b) } @derived ],
		by_pred    => \%by_pred_sorted,
		steps      => $steps,
		provenance => \%prov,
	};
}

# ---- explanation ----------------------------------------------------------

# A chain of first derivations, leaves first. A fact with no provenance is a
# base fact and contributes no step of its own.
sub _datalog_proof {
	my ($key, $prov, $seen, $depth) = @_;
	return [] if $depth > 100;
	return [] if !$prov->{$key} || $seen->{$key}++;
	my $step = $prov->{$key};
	my @chain;
	for my $atom ( @{ $step->{body} } ) {
		push @chain, @{ _datalog_proof(_datalog_key($atom), $prov, $seen, $depth + 1) };
	}
	push @chain, {
		head => $step->{head},
		rule => $step->{rule},
		body => $step->{body},
	};
	return \@chain;
}

sub datalog_explain {
	my ($program, $edb, $goal, $opts) = @_;
	my $eval = datalog_eval($program, $edb, $opts);
	return $eval unless $eval->{ok};
	return { ok => 0, error => 'bad_goal' } unless ref $goal eq 'ARRAY' && @$goal;
	my $bucket = $eval->{by_pred}{ $goal->[0] } || [];
	my $found;
	for my $fact (@$bucket) {
		if (_datalog_match($goal, $fact, {})) {
			$found = $fact;
			last;
		}
	}
	return { ok => 1, proved => 0, proof => [] } unless $found;
	my $proof = _datalog_proof(_datalog_key($found), $eval->{provenance}, {}, 0);
	return { ok => 1, proved => 1, proof => $proof };
}

1;
