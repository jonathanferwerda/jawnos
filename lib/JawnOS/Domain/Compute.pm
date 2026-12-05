package subs;

# Compute: the closed expression evaluator behind the jawncode `compute`
# primitive. A definition may ask the house to add numbers or join strings, but
# it must never reach Perl: there are no identifiers, calls, IO, regexes or
# macros here, only a fixed token set parsed by hand. The source is capped so a
# definition cannot make the manager spend unbounded time on one string.
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;

our $COMPUTE_MAX_LEN = 256;

# Grammar (lowest precedence first):
#
#   or       := and ( 'or' and )*
#   and      := not ( 'and' not )*
#   not      := 'not' not | comparison
#   compare  := additive ( ( '==' | '!=' | '<' | '<=' | '>' | '>=' ) additive )?
#   additive := multiply ( ( '+' | '-' ) multiply )*
#   multiply := unary ( ( '*' | '/' | '%' ) unary )*
#   unary    := '-' unary | primary
#   primary  := number | string | 'true' | 'false' | '(' or ')'
#
# `+` is numeric addition when both sides are numbers and concatenation when
# both are strings; mixing types is a type error. `and`, `or` and `not` take
# the booleans a comparison or a true/false literal produces, never a number's
# truthiness. `and` and `or` short-circuit: the right operand is parsed for
# syntax but not evaluated once the left decides the result, so `false and 1/0`
# is false and `true or 1/0` is true. Anything outside this grammar - an
# identifier, a call, a stray character - is refused.
sub compute_eval {
	my ($expr) = @_;
	return { ok => 0, error => 'expression_required' }
		unless defined $expr && !ref $expr;
	return { ok => 0, error => 'expression_too_long' }
		if length($expr) > $COMPUTE_MAX_LEN;
	return { ok => 0, error => 'expression_empty' } unless length $expr;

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

	my ($or, $and, $not, $compare, $add, $multiply, $unary, $primary);
	# Set while parsing the right operand of a short-circuited `and`/`or`: the
	# tokens are still consumed and syntax-checked, but no operation runs, so a
	# division by zero or type error on that side is never reached.
	my $skip = 0;

	$primary = sub {
		my $tk = $peek->();
		return $fail->('unexpected_end') unless $tk;
		return { t => 'num', v => $take->()->{'v'} } if $tk->{'k'} eq 'num';
		return { t => 'str', v => $take->()->{'v'} } if $tk->{'k'} eq 'str';
		if ($is_kw->($tk, 'true'))  { $take->(); return { t => 'bool', v => 1 }; }
		if ($is_kw->($tk, 'false')) { $take->(); return { t => 'bool', v => 0 }; }
		if ($is_op->($tk, '(')) {
			$take->();
			my $v = $or->();
			return undef unless $v;
			my $close = $peek->();
			return $fail->('expected_close_paren') unless $is_op->($close, ')');
			$take->();
			return $v;
		}
		return $fail->('unexpected_token');
	};

	$unary = sub {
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

	my $value = $or->();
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
# escapes below, the comparison/arithmetic operators, parentheses, and the
# three word operators. A word that is not one of those is an identifier and
# refuses the whole expression; so does any character not named here.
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
		if ($ch =~ m{[-+*/%()<>]}) {
			push @tokens, { k => 'op', v => $ch };
			$i++;
			next;
		}
		if ($ch =~ /[A-Za-z_]/) {
			my $rest = substr($src, $i);
			$rest =~ /^([A-Za-z_][A-Za-z0-9_]*)/;
			my $word = $1;
			return (undef, 'identifier_not_allowed')
				unless defined $word && $word =~ /^(?:and|or|not|true|false)$/;
			push @tokens, { k => 'kw', v => $word };
			$i += length $word;
			next;
		}
		return (undef, 'unexpected_character');
	}
	return (\@tokens, undef);
}

1;
