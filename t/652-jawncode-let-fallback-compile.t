# tests-for: lib/JawnOS/Domain/CapabilityLang.pm perl/help.pl
# covers:    Program result bindings and wrapped steps in the compiler/IR:
#            (let NAME (call ...)) emits a call step with `bind`, a $name arg
#            emits { result => NAME }, (fallback ...) / (optional ...) /
#            (retry N ...) emit their wrapper shapes, effect/fingerprint recurse
#            through a wrapper, and the flat-scope refusals name what is wrong
#            (unknown_result with a suggestion, let_inside_wrapper,
#            nested_wrapper, bad retry count, an unknown capability or a bad
#            argument inside a wrapper). The Guide prompt still offers a wrapped
#            step's unbound slots through definition_prompt_facts.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;

require JawnOS::Domain::Loader;

my $caps = <<'LANG';
(define-capability (find-place)
  (words "find a place")
  (slots (query string required))
  (surfaces :guide)
  (does (say "found")))

(define-capability (show-place)
  (words "show the place")
  (slots (place string required))
  (surfaces :guide)
  (does (app "maps" "show" (place $place))))

(define-capability (set-light)
  (words "set the light")
  (slots (where string required) (mode string))
  (surfaces :guide)
  (does (app "house" "set_light" (where $where))))

(define-capability (set-volume)
  (words "set the volume")
  (slots (level number (range 0 100) required))
  (surfaces :guide)
  (does (say "set")))

(define-capability (compute-thing)
  (words "compute it")
  (slots (expr string required))
  (surfaces :guide)
  (does (compute "1 + 1")))
LANG

my $compile = sub {
	my ($extra) = @_;
	return subs::capability_lang_compile($caps . ($extra // ''), action_kind => sub { 'write' });
};

# ---- the four step forms and a result reference ---------------------------
my $program = <<'LANG';
(program errand
  (let spot (call "find-place" (query "coffee")))
  (call "show-place" (place $spot))
  (fallback (call "set-light" (where "kitchen") (mode "warm"))
            (call "set-light" (where "hall")))
  (optional (call "set-light" (where "porch")))
  (retry 3 (call "compute-thing" (expr "1 + 1"))))
LANG

my $c = $compile->($program);
ok($c->{ok}, 'a program with let/fallback/optional/retry compiles')
	or diag explain $c->{errors};
is(scalar @{ $c->{programs} }, 1, 'one program');
my $p = $c->{programs}[0];

is_deeply(
	$p->{steps}[0],
	{
		capability  => 'find_place',
		args        => { query => 'coffee' },
		effect      => 'read',
		group       => 'records',
		fingerprint => 0,
		bind        => 'spot',
	},
	'a top-level let is a call step carrying its bind name',
);

is_deeply(
	$p->{steps}[1],
	{
		capability  => 'show_place',
		args        => { place => { result => 'spot' } },
		effect      => 'write',
		group       => 'records',
		fingerprint => 0,
	},
	'a $name that names an earlier let compiles to { result => name }',
);

is_deeply(
	$p->{steps}[2],
	{
		kind  => 'fallback',
		steps => [
			{
				capability  => 'set_light',
				args        => { where => 'kitchen', mode => 'warm' },
				effect      => 'write',
				group       => 'records',
				fingerprint => 0,
			},
			{
				capability  => 'set_light',
				args        => { where => 'hall' },
				effect      => 'write',
				group       => 'records',
				fingerprint => 0,
			},
		],
	},
	'a fallback is { kind, steps } with exactly two call steps',
);

is_deeply(
	$p->{steps}[3],
	{
		kind => 'optional',
		step => {
			capability  => 'set_light',
			args        => { where => 'porch' },
			effect      => 'write',
			group       => 'records',
			fingerprint => 0,
		},
	},
	'an optional is { kind, step }',
);

is_deeply(
	$p->{steps}[4],
	{
		kind     => 'retry',
		attempts => 3,
		step     => {
			capability  => 'compute_thing',
			args        => { expr => '1 + 1' },
			effect      => 'compute',
			group       => 'records',
			fingerprint => 1,
		},
	},
	'a retry is { kind, attempts, step }',
);

is($p->{effect}, 'compute', 'the program effect is the max over every step, recursing into wrappers');
ok($p->{fingerprint}, 'the fingerprint propagates from inside a retry wrapper');

# ---- effect LUB and fingerprint propagation across branches ----------------
my $risky = $compile->('(program risky'
	. ' (fallback (call "find-place" (query "x")) (call "compute-thing" (expr "y"))))');
ok($risky->{ok}, 'a compute only inside a fallback branch compiles')
	or diag explain $risky->{errors};
is($risky->{programs}[0]{effect}, 'compute', 'a compute branch lifts the program to compute');
ok($risky->{programs}[0]{fingerprint}, 'and turns on the fingerprint');

my $mixed = $compile->('(program mixed'
	. ' (fallback (call "find-place" (query "x")) (call "set-light" (where "k"))))');
is($mixed->{programs}[0]{effect}, 'write', 'a read branch beside a write branch is write');
ok(!$mixed->{programs}[0]{fingerprint}, 'no branch needs the fingerprint');

my $quiet = $compile->('(program quiet (optional (call "find-place" (query "x"))))');
is($quiet->{programs}[0]{effect}, 'read', 'a read-only optional stays read');
ok(!$quiet->{programs}[0]{fingerprint}, 'and needs no fingerprint');

my $again = $compile->('(program again (retry 2 (call "compute-thing" (expr "z"))))');
is($again->{programs}[0]{effect}, 'compute', 'a compute inside retry is compute');
ok($again->{programs}[0]{fingerprint}, 'and needs the fingerprint');

# A result reference skips the literal type/range check but the slot must exist.
my $wired = $compile->(
	'(program wired (let lvl (call "find-place" (query "x")))'
	. ' (call "set-volume" (level $lvl)))');
ok($wired->{ok}, 'a result fed to a range-checked number slot compiles')
	or diag explain $wired->{errors};
is_deeply($wired->{programs}[0]{steps}[1]{args}{level}, { result => 'lvl' },
	'the runtime value is kept as a result reference, not range-checked');

# ---- refusals --------------------------------------------------------------
my $has = sub {
	my ($r, $code) = @_;
	return scalar grep { $_ eq $code } @{ $r->{errors} || [] };
};

my $bad_result = $compile->(
	'(program bad-result (let spot (call "find-place" (query "x")))'
	. ' (call "show-place" (place $spt)))');
ok(!$bad_result->{ok}, 'a $name with no earlier binding is refused');
ok($has->($bad_result, 'unknown_result:spt'), 'the refusal names the unknown result');
my ($res_diag) = grep { ($_->{code} // '') eq 'unknown_result:spt' } @{ $bad_result->{diagnostics} };
is($res_diag && $res_diag->{suggest}, 'spot', 'and suggests the nearest bound name');
ok($res_diag && $res_diag->{line} >= 1 && $res_diag->{column} >= 1,
	'with a line and a column');

my $bad_let = $compile->(
	'(program bad-let (optional (let x (call "find-place" (query "x")))))');
ok(!$bad_let->{ok}, 'a let inside a wrapper is refused');
ok($has->($bad_let, 'let_inside_wrapper'), 'the refusal says let_inside_wrapper');
my ($let_diag) = grep { ($_->{code} // '') eq 'let_inside_wrapper' } @{ $bad_let->{diagnostics} };
ok($let_diag && $let_diag->{line} >= 1 && $let_diag->{column} >= 1,
	'with a line and a column');

my $bad_nested = $compile->(
	'(program bad-nested'
	. ' (fallback (call "find-place" (query "x"))'
	. ' (optional (call "find-place" (query "y")))))');
ok(!$bad_nested->{ok}, 'a wrapper inside a wrapper is refused');
ok($has->($bad_nested, 'nested_wrapper'), 'the refusal says nested_wrapper');

foreach my $n ('0', '6', '2.5', 'x') {
	my $r = $compile->('(program bad-retry (retry ' . $n . ' (call "find-place" (query "x"))))');
	ok(!$r->{ok}, "retry count $n is refused");
	ok($has->($r, 'bad_retry_count'), "and names bad_retry_count for $n");
}

# exactly two fallback branches
my $one_branch = $compile->('(program one-branch (fallback (call "find-place" (query "x"))))');
ok(!$one_branch->{ok}, 'a fallback with one branch is refused');
ok($has->($one_branch, 'fallback_needs_two'), 'and names fallback_needs_two');

my $bad_cap = $compile->('(program bad-cap (optional (call "nope")))');
ok(!$bad_cap->{ok}, 'an unknown capability inside a wrapper is refused');
ok($has->($bad_cap, 'unknown_capability:nope'), 'and names the capability');

my $bad_missing = $compile->('(program bad-missing (optional (call "show-place")))');
ok(!$bad_missing->{ok}, 'a missing required argument inside a wrapper is refused');
ok($has->($bad_missing, 'missing_arg:show_place/place'), 'and names the slot');

my $bad_unknown = $compile->(
	'(program bad-unknown (optional (call "find-place" (bogus "x"))))');
ok(!$bad_unknown->{ok}, 'an unknown argument inside a wrapper is refused');
ok($has->($bad_unknown, 'unknown_arg:find_place/bogus'), 'and names the slot');

my $bad_res_slot = $compile->(
	'(program bad-res-slot (let spot (call "find-place" (query "x")))'
	. ' (call "find-place" (nosuch $spot)))');
ok(!$bad_res_slot->{ok}, 'a result fed to an unknown slot is still refused');
ok($has->($bad_res_slot, 'unknown_arg:find_place/nosuch'),
	'because the slot must exist even when the value is a result');

my $bad_literal = $compile->(
	'(program bad-literal (optional (call "set-volume" (level 150))))');
ok(!$bad_literal->{ok}, 'a bad literal inside a wrapper is still range-checked');
ok($has->($bad_literal, 'bad_arg:set_volume/level:max'), 'and names the range rule');

# ---- the prompt still offers a wrapped step's slots ------------------------
no warnings 'redefine';
sub subs::setting_grabber { return '' }
sub subs::agent_tool_active_bindings { return [] }
sub subs::agent_tool_active_gestures { return [] }
sub subs::agent_tool_active_definitions { return [] }

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';

my $bundle = {
	name     => 'errand',
	surfaces => [ 'guide' ],
	compiled => {
		kind         => 'program',
		capabilities => [
			{
				name     => 'find_place',
				desc     => 'find a place',
				surfaces => [ 'guide' ],
				slots    => { query => { type => 'string', required => 1 } },
			},
			{
				name     => 'show_place',
				desc     => 'show the place',
				surfaces => [ 'guide' ],
				slots    => { place => { type => 'string', required => 1 } },
			},
		],
		program => {
			steps => [
				{ capability => 'find_place', args => { query => 'coffee' }, bind => 'spot' },
				{
					kind  => 'fallback',
					steps => [
						{ capability => 'show_place', args => { place => { result => 'spot' } } },
						{ capability => 'show_place', args => {} },
					],
				},
				{ kind => 'retry', attempts => 2, step => { capability => 'find_place', args => {} } },
			],
		},
	},
};

my ($args, $desc) = help::definition_prompt_facts($bundle, 'guide');
is_deeply($args, [qw(place query)],
	'a wrapped step still offers its unbound slots to the model');
is($desc, 'run find a place, then show the place, then show the place, then find a place',
	'the description names each capability inside the wrappers');

my $specs = help::definition_slot_specs($bundle, 'guide');
is_deeply([ map { $_->{name} } @$specs ], [qw(place query)],
	'the schema of a wrapped step still reaches the prompt');

done_testing();
