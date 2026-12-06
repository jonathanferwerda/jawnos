package subs;

# Compute: the closed expression evaluator behind the jawncode `compute`
# primitive. A definition may ask the house to add numbers or join strings, but
# it must never reach Perl: there are no calls, IO, regexes or macros here, only
# a fixed token set parsed by hand. Identifiers resolve from an optional vars
# hash the caller supplies; `let` binds locally and `if` picks a branch. The
# source, the number of steps and the nesting depth are all capped so a
# definition cannot make the manager spend unbounded time on one string.
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;

our $COMPUTE_MAX_LEN   = 256;
our $COMPUTE_MAX_STEPS = 10_000;
our $COMPUTE_MAX_DEPTH = 64;

# Grammar (lowest precedence first):
#
#   expr     := 'let' ident '=' expr 'in' expr
#             | 'if' expr 'then' expr 'else' expr
#             | or
#   or       := and ( 'or' and )*
#   and      := not ( 'and' not )*
#   not      := 'not' not | comparison
#   compare  := additive ( ( '==' | '!=' | '<' | '<=' | '>' | '>=' ) additive )?
#   additive := multiply ( ( '+' | '-' ) multiply )*
#   multiply := unary ( ( '*' | '/' | '%' ) unary )*
#   unary    := '-' unary | primary
#   primary  := number | string | 'true' | 'false' | ident | '(' expr ')'
#
# An `ident` (bare `name`, or `$name` for the same reference) resolves from the
# vars hash passed as compute_eval's second argument: a number, a string or a
# boolean. An unknown name is refused as `identifier_not_allowed`, the same
# error an identifier produced before vars existed. A name followed by `(` is a
# call, which this grammar does not have, and is refused the same way.
#
# `let name = expr in expr` is lexical: the right-hand side is evaluated in the
# outer scope first, then the body sees the binding. Shadowing is allowed and a
# binding disappears when its body finishes.
#
# `if cond then a else b` requires `cond` to be a boolean (a comparison, a
# true/false literal, or a variable holding one); anything else is refused as
# `condition_not_boolean`. Only the taken branch is evaluated, but both are
# parsed, so a syntax error on the untaken side still refuses the expression.
#
# `+` is numeric addition when both sides are numbers and concatenation when
# both are strings; mixing types is a type error. `and`, `or` and `not` take
# the booleans a comparison or a true/false literal produces, never a number's
# truthiness. `and` and `or` short-circuit: the right operand is parsed for
# syntax but not evaluated once the left decides the result, so `false and 1/0`
# is false and `true or 1/0` is true. A skipped branch of `if` behaves the same.
#
# Work is bounded three ways: the source length (`$COMPUTE_MAX_LEN`), the number
# of evaluation steps (`$COMPUTE_MAX_STEPS`) and the nesting depth
# (`$COMPUTE_MAX_DEPTH`). Exceeding either of the latter two is
# `expression_too_complex`; nothing here can loop without consuming a token.
sub compute_eval {
	my ($expr, $vars) = @_;
	return { ok => 0, error => 'expression_required' }
		unless defined $expr && !ref $expr;
	return { ok => 0, error => 'expression_too_long' }
		if length($expr) > $COMPUTE_MAX_LEN;
	return { ok => 0, error => 'expression_empty' } unless length $expr;

	# A vars value is a plain scalar (number if it looks numeric, else string),
	# a scalar ref to 1/0 for a boolean, or an explicit `{ num => }` /
	# `{ str => }` / `{ bool => }` wrapper when the caller needs the type to
	# survive a numeric-looking string.
	my $to_value = sub {
		my ($v) = @_;
		if (ref $v eq 'SCALAR') {
			return { t => 'bool', v => ($$v ? 1 : 0) };
		}
		if (ref $v eq 'HASH') {
			return { t => 'bool', v => ($v->{'bool'} ? 1 : 0) }
				if exists $v->{'bool'};
			return { t => 'num', v => 0 + $v->{'num'} }
				if exists $v->{'num'} && defined $v->{'num'} && !ref $v->{'num'};
			return { t => 'str', v => $v->{'str'} }
				if exists $v->{'str'} && defined $v->{'str'} && !ref $v->{'str'};
			return undef;
		}
		return undef if ref $v || !defined $v;
		return { t => 'num', v => 0 + $v }
			if $v =~ /^[-+]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][-+]?\d+)?$/;
		return { t => 'str', v => "$v" };
	};

	my %env;
	if (defined $vars) {
		return { ok => 0, error => 'variable_table_invalid' }
			unless ref $vars eq 'HASH';
		for my $name (keys %$vars) {
			return { ok => 0, error => 'variable_name_invalid' }
				unless defined $name && $name =~ /^[A-Za-z_][A-Za-z0-9_]*$/;
			my $value = $to_value->($vars->{$name});
			return { ok => 0, error => 'variable_type_error' } unless $value;
			$env{$name} = $value;
		}
	}

	my ($tokens, $lex_error) = _compute_lex($expr);
	return { ok => 0, error => $lex_error } if defined $lex_error;

	my $i = 0;
	my $error = '';
	my $fail = sub {
		$error = $_[0] unless length $error;
		return undef;
	};
	my $peek = sub { return $i < @$tokens ? $tokens->[$i] : undef };
	my $take = sub { return $i < @$tokens ? $tokens->[$i++] : undef };
	my $is_op = sub {
		my ($tk, @ops) = @_;
		return 0 unless $tk && $tk->{'k'} eq 'op';
		return scalar grep { $_ eq $tk->{'v'} } @ops;
	};
	my $is_kw = sub {
		my ($tk, $word) = @_;
		return $tk && $tk->{'k'} eq 'kw' && $tk->{'v'} eq $word;
	};

	# Fuel and depth. Both are package variables so a test can lower them; the
	# defaults bound even the worst expression the length cap admits.
	my $steps = 0;
	my $max_steps = (defined $COMPUTE_MAX_STEPS && $COMPUTE_MAX_STEPS > 0)
		? $COMPUTE_MAX_STEPS : 10_000;
	my $burn = sub {
		return 1 if ++$steps <= $max_steps;
		return $fail->('expression_too_complex');
	};
	my $depth = 0;
	my $max_depth = (defined $COMPUTE_MAX_DEPTH && $COMPUTE_MAX_DEPTH > 0)
		? $COMPUTE_MAX_DEPTH : 64;

	my ($expr_rule, $body, $or, $and, $not, $compare, $add, $multiply, $unary, $primary);
	# Set while parsing the right operand of a short-circuited `and`/`or`, or
	# the untaken branch of an `if`: the tokens are still consumed and
	# syntax-checked, but no operation runs, so a division by zero or type
	# error on that side is never reached.
	my $skip = 0;

	$primary = sub {
		$burn->() or return undef;
		my $tk = $peek->();
		return $fail->('unexpected_end') unless $tk;
		return { t => 'num', v => $take->()->{'v'} } if $tk->{'k'} eq 'num';
		return { t => 'str', v => $take->()->{'v'} } if $tk->{'k'} eq 'str';
		if ($is_kw->($tk, 'true'))  { $take->(); return { t => 'bool', v => 1 }; }
		if ($is_kw->($tk, 'false')) { $take->(); return { t => 'bool', v => 0 }; }
		if ($tk->{'k'} eq 'ident') {
			my $name = $take->()->{'v'};
			# `name(...)` is a call; this grammar has none.
			return $fail->('identifier_not_allowed') if $is_op->($peek->(), '(');
			return { t => 'skip', v => 0 } if $skip;
			return $fail->('identifier_not_allowed') unless exists $env{$name};
			return { t => $env{$name}->{'t'}, v => $env{$name}->{'v'} };
		}
		if ($is_op->($tk, '(')) {
			$take->();
			my $v = $expr_rule->();
			return undef unless $v;
			my $close = $peek->();
			return $fail->('expected_close_paren') unless $is_op->($close, ')');
			$take->();
			return $v;
		}
		return $fail->('unexpected_token');
	};

	$unary = sub {
		$burn->() or return undef;
		my $tk = $peek->();
		if ($is_op->($tk, '-')) {
			$take->();
			my $v = $unary->();
			return undef unless $v;
			return { t => 'skip', v => 0 } if $skip;
			return $fail->('type_error') unless $v->{'t'} eq 'num';
			return { t => 'num', v => -$v->{'v'} };
		}
		return $primary->();
	};

	$multiply = sub {
		my $v = $unary->();
		return undef unless $v;
		while (1) {
			my $tk = $peek->();
			last unless $is_op->($tk, '*', '/', '%');
			$burn->() or return undef;
			my $op = $take->()->{'v'};
			my $r = $unary->();
			return undef unless $r;
			if ($skip) { $v = { t => 'skip', v => 0 }; next; }
			unless ($v->{'t'} eq 'num' && $r->{'t'} eq 'num') {
				return $fail->('type_error');
			}
			if ($op eq '*') {
				$v = { t => 'num', v => $v->{'v'} * $r->{'v'} };
			}
			elsif ($op eq '/') {
				return $fail->('division_by_zero') if $r->{'v'} == 0;
				$v = { t => 'num', v => $v->{'v'} / $r->{'v'} };
			}
			else {
				return $fail->('type_error')
					if $v->{'v'} != int($v->{'v'}) || $r->{'v'} != int($r->{'v'});
				return $fail->('division_by_zero') if $r->{'v'} == 0;
				$v = { t => 'num', v => $v->{'v'} % $r->{'v'} };
			}
		}
		return $v;
	};

	$add = sub {
		my $v = $multiply->();
		return undef unless $v;
		while (1) {
			my $tk = $peek->();
			last unless $is_op->($tk, '+', '-');
			$burn->() or return undef;
			my $op = $take->()->{'v'};
			my $r = $multiply->();
			return undef unless $r;
			if ($skip) { $v = { t => 'skip', v => 0 }; next; }
			if ($op eq '+') {
				if ($v->{'t'} eq 'num' && $r->{'t'} eq 'num') {
					$v = { t => 'num', v => $v->{'v'} + $r->{'v'} };
				}
				elsif ($v->{'t'} eq 'str' && $r->{'t'} eq 'str') {
					$v = { t => 'str', v => $v->{'v'} . $r->{'v'} };
				}
				else {
					return $fail->('type_error');
				}
			}
			else {
				unless ($v->{'t'} eq 'num' && $r->{'t'} eq 'num') {
					return $fail->('type_error');
				}
				$v = { t => 'num', v => $v->{'v'} - $r->{'v'} };
			}
		}
		return $v;
	};

	$compare = sub {
		my $v = $add->();
		return undef unless $v;
		my $tk = $peek->();
		return $v unless $is_op->($tk, '==', '!=', '<', '<=', '>', '>=');
		$burn->() or return undef;
		my $op = $take->()->{'v'};
		my $r = $add->();
		return undef unless $r;
		return { t => 'skip', v => 0 } if $skip;
		my $res;
		if ($v->{'t'} eq 'num' && $r->{'t'} eq 'num') {
			my ($a, $b) = ($v->{'v'}, $r->{'v'});
			$res = $op eq '==' ? $a == $b
				: $op eq '!=' ? $a != $b
				: $op eq '<'  ? $a < $b
				: $op eq '<=' ? $a <= $b
				: $op eq '>'  ? $a > $b
				: $a >= $b;
		}
		elsif ($v->{'t'} eq 'str' && $r->{'t'} eq 'str') {
			my ($a, $b) = ($v->{'v'}, $r->{'v'});
			$res = $op eq '==' ? $a eq $b
				: $op eq '!=' ? $a ne $b
				: $op eq '<'  ? $a lt $b
				: $op eq '<=' ? $a le $b
				: $op eq '>'  ? $a gt $b
				: $a ge $b;
		}
		else {
			return $fail->('type_error');
		}
		return { t => 'bool', v => ($res ? 1 : 0) };
	};

	$not = sub {
		my $tk = $peek->();
		if ($is_kw->($tk, 'not')) {
			$take->();
			my $v = $not->();
			return undef unless $v;
			return { t => 'skip', v => 0 } if $skip;
			return $fail->('type_error') unless $v->{'t'} eq 'bool';
			return { t => 'bool', v => ($v->{'v'} ? 0 : 1) };
		}
		return $compare->();
	};

	$and = sub {
		my $v = $not->();
		return undef unless $v;
		while (1) {
			my $tk = $peek->();
			last unless $is_kw->($tk, 'and');
			$burn->() or return undef;
			$take->();
			if (!$skip) {
				return $fail->('type_error') unless $v->{'t'} eq 'bool';
				if (!$v->{'v'}) {
					my $saved = $skip;
					$skip = 1;
					my $r = $not->();
					$skip = $saved;
					return undef unless $r;
					$v = { t => 'bool', v => 0 };
					next;
				}
			}
			my $r = $not->();
			return undef unless $r;
			if ($skip) { $v = { t => 'skip', v => 0 }; next; }
			return $fail->('type_error') unless $r->{'t'} eq 'bool';
			$v = { t => 'bool', v => ($v->{'v'} && $r->{'v'} ? 1 : 0) };
		}
		return $v;
	};

	$or = sub {
		my $v = $and->();
		return undef unless $v;
		while (1) {
			my $tk = $peek->();
			last unless $is_kw->($tk, 'or');
			$burn->() or return undef;
			$take->();
			if (!$skip) {
				return $fail->('type_error') unless $v->{'t'} eq 'bool';
				if ($v->{'v'}) {
					my $saved = $skip;
					$skip = 1;
					my $r = $and->();
					$skip = $saved;
					return undef unless $r;
					$v = { t => 'bool', v => 1 };
					next;
				}
			}
			my $r = $and->();
			return undef unless $r;
			if ($skip) { $v = { t => 'skip', v => 0 }; next; }
			return $fail->('type_error') unless $r->{'t'} eq 'bool';
			$v = { t => 'bool', v => ($v->{'v'} || $r->{'v'} ? 1 : 0) };
		}
		return $v;
	};

	# The expression form: `let`, `if`, or the boolean chain. Only the top of an
	# expression, a parenthesised group, a let side or an if branch reaches here,
	# so a let/if used as an operand needs parentheses.
	$body = sub {
		my $tk = $peek->();
		return $or->() unless $tk && $tk->{'k'} eq 'kw';
		if ($is_kw->($tk, 'let')) {
			$take->();
			my $name_tk = $peek->();
			return $fail->('expected_identifier')
				unless $name_tk && $name_tk->{'k'} eq 'ident';
			my $name = $take->()->{'v'};
			return $fail->('expected_equals') unless $is_op->($peek->(), '=');
			$take->();
			# The right-hand side is evaluated before the binding exists.
			my $value = $expr_rule->();
			return undef unless $value;
			return $fail->('expected_in') unless $is_kw->($peek->(), 'in');
			$take->();
			my $had = exists $env{$name};
			my $old = $env{$name};
			$env{$name} = $value;
			my $body_v = $expr_rule->();
			if ($had) { $env{$name} = $old } else { delete $env{$name} }
			return $body_v;
		}
		if ($is_kw->($tk, 'if')) {
			$take->();
			my $cond = $expr_rule->();
			return undef unless $cond;
			return $fail->('expected_then') unless $is_kw->($peek->(), 'then');
			$take->();
			if ($skip) {
				# Both sides are only syntax-checked inside an already skipped
				# expression.
				my $a = $expr_rule->();
				return undef unless $a;
				return $fail->('expected_else') unless $is_kw->($peek->(), 'else');
				$take->();
				my $b = $expr_rule->();
				return undef unless $b;
				return { t => 'skip', v => 0 };
			}
			return $fail->('condition_not_boolean')
				unless $cond->{'t'} eq 'bool';
			my $taken = $cond->{'v'} ? 1 : 0;
			my $a;
			if ($taken) {
				$a = $expr_rule->();
				return undef unless $a;
			}
			else {
				my $saved = $skip;
				$skip = 1;
				$a = $expr_rule->();
				$skip = $saved;
				return undef unless $a;
			}
			return $fail->('expected_else') unless $is_kw->($peek->(), 'else');
			$take->();
			if ($taken) {
				my $saved = $skip;
				$skip = 1;
				my $b = $expr_rule->();
				$skip = $saved;
				return undef unless $b;
				return $a;
			}
			my $b = $expr_rule->();
			return undef unless $b;
			return $b;
		}
		return $or->();
	};

	$expr_rule = sub {
		$burn->() or return undef;
		if (++$depth > $max_depth) {
			--$depth;
			return $fail->('expression_too_complex');
		}
		my $v = $body->();
		--$depth;
		return $v;
	};

	my $value = $expr_rule->();
	return { ok => 0, error => length $error ? $error : 'invalid_expression' }
		unless $value;
	return { ok => 0, error => 'trailing_input' } if $i < @$tokens;
	if ($value->{'t'} eq 'bool') {
		return {
			ok     => 1,
			value  => ($value->{'v'} ? 1 : 0),
			type   => 'bool',
			speech => ($value->{'v'} ? 'true' : 'false'),
		};
	}
	return { ok => 1, value => $value->{'v'}, type => $value->{'t'} };
}

# A fixed lexer: numbers (int or decimal), double-quoted strings with the five
# escapes below, the comparison/arithmetic operators, parentheses, `=` for a
# let binding, the three boolean/word operators plus the let/if keywords, and
# identifiers. `$name` is the same identifier as `name`. Anything else is
# refused.
sub _compute_lex {
	my ($src) = @_;
	my @tokens;
	my $i = 0;
	my $len = length $src;
	while ($i < $len) {
		my $ch = substr($src, $i, 1);
		if ($ch =~ /\s/) { $i++; next; }
		if ($ch =~ /\d/ || ($ch eq '.' && substr($src, $i + 1, 1) =~ /\d/)) {
			my $rest = substr($src, $i);
			$rest =~ /^((?:\d+(?:\.\d+)?|\.\d+))/;
			my $text = $1;
			return (undef, 'invalid_number') unless defined $text && length $text;
			push @tokens, { k => 'num', v => 0 + $text };
			$i += length $text;
			next;
		}
		if ($ch eq '"') {
			$i++;
			my $out = '';
			my $closed = 0;
			while ($i < $len) {
				my $c = substr($src, $i, 1);
				if ($c eq '"') { $i++; $closed = 1; last; }
				if ($c eq '\\') {
					my $n = substr($src, $i + 1, 1);
					return (undef, 'invalid_escape') unless length $n;
					if    ($n eq 'n')  { $out .= "\n" }
					elsif ($n eq 't')  { $out .= "\t" }
					elsif ($n eq 'r')  { $out .= "\r" }
					elsif ($n eq '"')  { $out .= '"' }
					elsif ($n eq '\\') { $out .= '\\' }
					else { return (undef, 'invalid_escape') }
					$i += 2;
					next;
				}
				$out .= $c;
				$i++;
			}
			return (undef, 'unterminated_string') unless $closed;
			push @tokens, { k => 'str', v => $out };
			next;
		}
		my $two = substr($src, $i, 2);
		if ($two eq '==' || $two eq '!=' || $two eq '<=' || $two eq '>=') {
			push @tokens, { k => 'op', v => $two };
			$i += 2;
			next;
		}
		if ($ch eq '$') {
			my $rest = substr($src, $i + 1);
			$rest =~ /^([A-Za-z_][A-Za-z0-9_]*)/;
			my $name = $1;
			return (undef, 'unexpected_character')
				unless defined $name && length $name;
			push @tokens, { k => 'ident', v => $name };
			$i += 1 + length $name;
			next;
		}
		if ($ch =~ m{[-+*/%()<>=]}) {
			push @tokens, { k => 'op', v => $ch };
			$i++;
			next;
		}
		if ($ch =~ /[A-Za-z_]/) {
			my $rest = substr($src, $i);
			$rest =~ /^([A-Za-z_][A-Za-z0-9_]*)/;
			my $word = $1;
			if ($word =~ /^(?:and|or|not|true|false|let|in|if|then|else)$/) {
				push @tokens, { k => 'kw', v => $word };
			}
			else {
				push @tokens, { k => 'ident', v => $word };
			}
			$i += length $word;
			next;
		}
		return (undef, 'unexpected_character');
	}
	return (\@tokens, undef);
}

1;
