# tests-for: lib/JawnOS/Domain/Datalog.pm
# covers:    The bounded stratified Datalog evaluator: a join over facts, a
#            stratified `not`, the `lt`/`within` filters, recursion to a
#            fixpoint, dedupe and deterministic output, refusal of malformed
#            sources and unstratified negation, the hard step/fact budgets, and
#            a `datalog_explain` proof chain.

use strict;
use warnings;
no warnings 'once';
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

require "$FindBin::Bin/../lib/JawnOS/Domain/Datalog.pm";

sub has_term {
	my ($list, $want) = @_;
	my $key = join("\x1f", map { defined $_ ? "$_" : '' } @$want);
	for my $term ( @{ $list || [] } ) {
		return 1 if join("\x1f", map { defined $_ ? "$_" : '' } @$term) eq $key;
	}
	return 0;
}

# --------------------------------------------------------------- read + join
my $join_src = <<'SRC';
(fact (parent alice bob))
(fact (parent bob carol))
(rule (grandparent ?x ?z) (parent ?x ?y) (parent ?y ?z))
SRC

my $read = &subs::datalog_read($join_src);
ok($read->{ok}, 'a well-formed program reads');
is(scalar @{ $read->{facts} }, 2, 'both facts are read');
is(scalar @{ $read->{rules} }, 1, 'the rule is read');
is_deeply($read->{rules}[0]{head}, [ 'grandparent', '?x', '?z' ], 'the head keeps its variables');
is(scalar @{ $read->{rules}[0]{body} }, 2, 'the body keeps both goals');

my $join = &subs::datalog_eval($join_src, []);
ok($join->{ok}, 'the join evaluates');
is_deeply($join->{by_pred}{grandparent}, [ [ 'grandparent', 'alice', 'carol' ] ],
	'one grandparent follows from two parents');
is(scalar @{ $join->{derived} }, 1, 'the derived fact is reported as derived');

# ------------------------------------------------------------ stratified not
my $neg_src = <<'SRC';
(fact (person alice))
(fact (person bob))
(fact (rest_logged bob))
(rule (needs ?p) (person ?p) (not (rest_logged ?p)))
SRC
my $neg = &subs::datalog_eval($neg_src, []);
ok($neg->{ok}, 'a stratified negation evaluates');
is_deeply($neg->{by_pred}{needs}, [ [ 'needs', 'alice' ] ],
	'only the person with no rest_logged fact is derived');

# ----------------------------------------------------- lt and within filters
my $filter_src = <<'SRC';
(fact (exp a chest pain 1 1000 2026-12-01))
(fact (exp a chest pain 1 2000 2026-12-01))
(fact (exp a chest pain 1 9000 2026-12-01))
(rule (pair ?p ?x ?y)
  (exp ?p chest pain ?s1 ?x ?d1)
  (exp ?p chest pain ?s2 ?y ?d2)
  (lt ?x ?y)
  (within ?x ?y 5000))
SRC
my $filter = &subs::datalog_eval($filter_src, []);
ok($filter->{ok}, 'the comparison filters evaluate');
is_deeply($filter->{by_pred}{pair}, [ [ 'pair', 'a', 1000, 2000 ] ],
	'lt keeps the order and within keeps only the close pair');
is(scalar @{ $filter->{by_pred}{pair} }, 1, 'the far pair is filtered out');

# --------------------------------------------------------------- recursion
my $rec_src = <<'SRC';
(fact (edge a b))
(fact (edge b c))
(fact (edge c d))
(rule (reach ?x ?y) (edge ?x ?y))
(rule (reach ?x ?z) (reach ?x ?y) (edge ?y ?z))
SRC
my $rec = &subs::datalog_eval($rec_src, []);
ok($rec->{ok}, 'a recursive rule reaches a fixpoint');
is(scalar @{ $rec->{by_pred}{reach} }, 6, 'reach is the transitive closure of three edges');
ok(has_term($rec->{by_pred}{reach}, [ 'reach', 'a', 'd' ]), 'the far end is reached');

# ---------------------------------------------------- dedupe and determinism
my $dup_src = <<'SRC';
(fact (p a))
(fact (p b))
(rule (q ?x) (p ?x))
(rule (q ?x) (p ?x))
SRC
my $dup = &subs::datalog_eval($dup_src, []);
is_deeply($dup->{by_pred}{q}, [ [ 'q', 'a' ], [ 'q', 'b' ] ],
	'a duplicate rule and repeated facts do not duplicate output');

my $first  = join('|', map { join(',', @$_) } @{ $dup->{facts} });
my $second = join('|', map { join(',', @$_) } @{ &subs::datalog_eval($dup_src, [])->{facts} });
is($second, $first, 'the fact set is deterministic across runs');

# ------------------------------------------------------ malformed sources
my $var_fact = &subs::datalog_read('(fact (p ?x))');
ok(!$var_fact->{ok}, 'a fact with a variable is refused');
is($var_fact->{error}, 'variable_in_fact', 'and says why');

my $fn_term = &subs::datalog_read('(fact (p (f a)))');
ok(!$fn_term->{ok}, 'a function term is refused');
is($fn_term->{error}, 'function_term', 'and says why');

my $unknown = &subs::datalog_read('(bogus (p a))');
ok(!$unknown->{ok}, 'an unknown top-level form is refused');
is($unknown->{error}, 'unknown_top_level', 'with its own reason');

my $empty_body = &subs::datalog_read('(rule (h ?x))');
ok(!$empty_body->{ok}, 'a rule with no body is refused');
is($empty_body->{error}, 'malformed_rule', 'with its own reason');

my $bad_goal = &subs::datalog_read('(rule (h ?x) (p (f ?x)))');
ok(!$bad_goal->{ok}, 'a function term in a rule body is refused');
is($bad_goal->{error}, 'function_term', 'with its own reason');

# --------------------------------------------------- unstratified negation
my $unstrat = <<'SRC';
(fact (seed a))
(rule (p ?x) (seed ?x) (not (p ?x)))
SRC
my $bad = &subs::datalog_eval($unstrat, []);
ok(!$bad->{ok}, 'recursion through negation is refused');
is($bad->{error}, 'unstratified_negation', 'and names the stratification failure');

# --------------------------------------------------------------- budgets
my $step = &subs::datalog_eval($rec_src, [], { max_steps => 2 });
ok(!$step->{ok}, 'a tiny step budget refuses');
is($step->{error}, 'step_budget', 'and names the step budget');

my $fact_budget = &subs::datalog_eval($rec_src, [], { max_facts => 3 });
ok(!$fact_budget->{ok}, 'a tiny fact budget refuses');
is($fact_budget->{error}, 'fact_budget', 'and names the fact budget');

# --------------------------------------------------------------- explanation
my $explain = &subs::datalog_explain($join_src, [], [ 'grandparent', 'alice', 'carol' ]);
ok($explain->{ok}, 'the explain call runs');
ok($explain->{proved}, 'the goal is proved');
ok(ref $explain->{proof} eq 'ARRAY' && @{ $explain->{proof} } >= 1, 'a proof chain is returned');
my $step0 = $explain->{proof}[-1];
is_deeply($step0->{head}, [ 'grandparent', 'alice', 'carol' ], 'the last step is the goal');
is($step0->{rule}, 0, 'the rule index points at the grandparent rule');
is(scalar @{ $step0->{body} }, 2, 'the step keeps the two parents it joined');
ok(has_term($step0->{body}, [ 'parent', 'alice', 'bob' ]), 'the first body atom is ground');
ok(has_term($step0->{body}, [ 'parent', 'bob', 'carol' ]), 'the second body atom is ground');

my $no_proof = &subs::datalog_explain($join_src, [], [ 'grandparent', 'bob', 'alice' ]);
ok($no_proof->{ok}, 'an unprovable goal still runs');
ok(!$no_proof->{proved}, 'and reports not proved');
is_deeply($no_proof->{proof}, [], 'with an empty proof');

# ------------------------------------------------------- the join index
# A dense three-way self-join: 300 experiences, one person, five zones and
# twenty kinds (100 zone/kind combinations of three tightly spaced facts),
# timestamps spread across the seven-day window and every triple inside 72
# hours. Without an index this scans hundreds of thousands of candidates; with
# the per-position index each bound atom scans its smallest bucket narrowed by
# the other bound positions, so the whole evaluation stays well inside the
# default 50k step budget.
my $recur_src = <<'SRC';
(rule (recur ?p ?z ?k ?d)
  (exp ?p ?z ?k ?sev1 ?t1 ?day1)
  (exp ?p ?z ?k ?sev2 ?t2 ?day2)
  (exp ?p ?z ?k ?sev3 ?t3 ?d)
  (lt ?t1 ?t2)
  (lt ?t2 ?t3)
  (within ?t1 ?t3 259200000))
SRC

my $span = 7 * 24 * 3600 * 1000;
my $base = 1_764_000_000_000;
my @exp_facts;
for my $c (0 .. 99) {
	my $zone = 'z' . ($c % 5);
	my $kind = 'k' . int($c / 5);
	for my $j (0 .. 2) {
		my $i  = 3 * $c + $j;
		my $ts = $base + int($i * $span / 300);
		push @exp_facts, [ 'exp', 'jon', $zone, $kind, 0.5, $ts, '2026-12-08' ];
	}
}

my $indexed = &subs::datalog_eval($recur_src, \@exp_facts);
ok($indexed->{ok}, 'a dense three-way recurrence evaluates under the default budget');
cmp_ok($indexed->{steps}, '<', 20_000,
	'the join index keeps the step count small against the 50k default');
note('indexed three-way recurrence steps: ' . $indexed->{steps});
ok(has_term($indexed->{by_pred}{recur}, [ 'recur', 'jon', 'z0', 'k0', '2026-12-08' ]),
	'and still derives the recurrence for a compact zone/kind');

# A predicate whose arguments are all unbound still scans its full bucket, so
# a plain one-atom rule keeps working.
my $unbound = &subs::datalog_eval('(rule (seen ?p) (exp ?p ?z ?k ?s ?t ?d))', \@exp_facts);
ok($unbound->{ok}, 'an all-unbound atom still evaluates');
is(scalar @{ $unbound->{by_pred}{seen} }, 1, 'and derives one distinct person');

# A ground bound value prunes to the facts that carry it.
my $absent = &subs::datalog_eval(
	'(rule (here ?z) (exp jon ?z ?k ?s ?t ?d))',
	\@exp_facts,
);
ok($absent->{ok}, 'a ground bound value evaluates');
is(scalar @{ $absent->{by_pred}{here} || [] }, 5, 'the five zones still derive');

my $missing = &subs::datalog_eval(
	'(rule (nope ?z) (exp nobody ?z ?k ?s ?t ?d))',
	\@exp_facts,
);
ok($missing->{ok}, 'a bound value with no facts evaluates to nothing');
ok(!$missing->{by_pred}{nope}, 'and derives no predicate facts');

done_testing();
