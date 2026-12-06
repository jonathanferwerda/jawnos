# tests-for: lib/JawnOS/Domain/CapabilityLang.pm perl/help.pl
# covers:    The capability contract, not just its executor: a slot carries a
#           type and a range/closed set/default; an example is a grounded
#           utterance plus the args it should produce; a bad example, a bad
#           program argument, a misspelled type/clause/primitive are refused
#           with a line/column diagnostic and a suggestion; and the Guide prompt
#           carries the schema and the example beside the action.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;

# ---- the compiler ----------------------------------------------------------
my $src = <<'LANG';
(define-capability (set-volume)
  (words "set the volume")
  (slots (volume number (range 0 100) (default 50) required)
         (target app (one-of "self" "all")))
  (example "set it to 40" (volume 40) (target "self"))
  (surfaces :guide)
  (does (app "sound" "set_volume" (volume $volume))))
LANG

my $r = subs::capability_lang_compile($src, action_kind => sub { 'write' });
ok($r->{ok}, 'the schema/example source compiles') or diag explain $r->{errors};
my $cap = $r->{capabilities}[0];
is($cap->{slots}{volume}{type}, 'number', 'the slot type is carried');
is($cap->{slots}{volume}{min}, 0, 'the range lower bound is carried');
is($cap->{slots}{volume}{max}, 100, 'the range upper bound is carried');
is($cap->{slots}{volume}{default}, 50, 'the default is carried');
is_deeply($cap->{slots}{target}{values}, [qw(self all)], 'one-of is the closed set');
is_deeply(
	$cap->{examples},
	[ { text => 'set it to 40', args => { volume => 40, target => 'self' } } ],
	'the example carries the utterance and its args',
);

my $bad_example = subs::capability_lang_compile(
	'(define-capability (too-loud) (words "x") (slots (volume number (range 0 100)))'
	. ' (example "too loud" (volume 150)) (surfaces :guide) (does (say "x")))',
	action_kind => sub { 'write' });
ok(!$bad_example->{ok}, 'an example outside the range is refused');
ok(grep { $_ eq 'example_bad_arg:volume:max' } @{ $bad_example->{errors} },
	'and the refusal names the rule');
my ($ex_diag) = grep { ($_->{code} // '') eq 'example_bad_arg:volume:max' } @{ $bad_example->{diagnostics} };
ok($ex_diag && $ex_diag->{line} >= 1 && $ex_diag->{column} >= 1,
	'the example refusal carries a line and a column');

my $bad_program_arg = subs::capability_lang_compile(
	'(define-capability (set-it) (words "set it") (slots (volume number (range 0 100)))'
	. ' (surfaces :guide) (does (say "x")))'
	. ' (program pp (call "set-it" (volume 150)))');
ok(!$bad_program_arg->{ok}, 'a program literal outside the range is refused');
ok(grep { $_ eq 'bad_arg:set_it/volume:max' } @{ $bad_program_arg->{errors} },
	'and the refusal names the capability and the rule');

my $bad_type = subs::capability_lang_compile(
	'(define-capability (typed) (words "x") (slots (volume numbr)) (surfaces :guide) (does (say "x")))');
ok(!$bad_type->{ok}, 'an unknown slot type is refused');
ok(grep { $_ eq 'bad_slot_type:volume:numbr' } @{ $bad_type->{errors} },
	'and the refusal names the type');
my ($type_diag) = grep { ($_->{code} // '') eq 'bad_slot_type:volume:numbr' } @{ $bad_type->{diagnostics} };
is($type_diag && $type_diag->{suggest}, 'number', 'and suggests the known type');

my $bad_range_type = subs::capability_lang_compile(
	'(define-capability (typed) (words "x") (slots (mode string (range 0 1))) (surfaces :guide) (does (say "x")))');
ok(!$bad_range_type->{ok}, 'a range on a non-number slot is refused');
ok(grep { $_ eq 'range_needs_number:mode' } @{ $bad_range_type->{errors} },
	'and names the slot');

my $bad_default = subs::capability_lang_compile(
	'(define-capability (typed) (words "x") (slots (volume number (range 0 100) (default 150)))'
	. ' (surfaces :guide) (does (say "x")))');
ok(!$bad_default->{ok}, 'a default outside the range is refused');
ok(grep { $_ eq 'bad_default:volume:max' } @{ $bad_default->{errors} },
	'and names the rule');

my $typo_clause = subs::capability_lang_compile(
	'(define-capability (typed) (words "x") (slots (volume number (ragne 0 100))) (surfaces :guide) (does (say "x")))');
ok(!$typo_clause->{ok}, 'an unknown slot clause is refused');
my ($clause_diag) = grep { ($_->{code} // '') eq 'unknown_slot_clause:volume:ragne' } @{ $typo_clause->{diagnostics} };
is($clause_diag && $clause_diag->{suggest}, 'range', 'and suggests the real clause');

my $typo_prim = subs::capability_lang_compile(<<'LANG');
(define-capability (oops)
  (words "x")
  (surfaces :guide)
  (does (opne-app "music")))
LANG
ok(!$typo_prim->{ok}, 'an unknown primitive is refused');
my ($prim_diag) = grep { ($_->{code} // '') =~ /^unknown_primitive:opne-app$/ } @{ $typo_prim->{diagnostics} };
ok($prim_diag && $prim_diag->{line} >= 3 && $prim_diag->{column} >= 1,
	'the primitive refusal points at the form');
is($prim_diag && $prim_diag->{suggest}, 'open-app', 'and suggests the real primitive');

my $h1 = subs::capability_lang_hash($cap);
$cap->{examples} = [ { text => 'set it loud', args => { volume => 90 } } ];
my $h2 = subs::capability_lang_hash($cap);
isnt($h1, $h2, 'an example is part of the reviewed hash');

# ---- the prompt projection -------------------------------------------------
no warnings 'redefine';
sub subs::setting_grabber { return '' }
sub subs::agent_tool_active_bindings { return [] }
sub subs::agent_tool_active_gestures { return [] }
sub subs::agent_tool_active_definitions {
	return [ {
		name     => 'set_volume',
		surfaces => [ 'guide' ],
		compiled => {
			kind       => 'capability',
			capability => {
				name     => 'set_volume',
				desc     => 'set the house volume',
				words    => [ 'set the volume' ],
				surfaces => [ 'guide' ],
				slots    => {
					volume => { type => 'number', min => 0, max => 100, required => 1, default => 50 },
					target => { type => 'app', values => [ qw(self all) ] },
				},
				examples => [ {
					text => 'set it to 40',
					args => { volume => 40, target => 'self' },
				} ],
			},
		},
	} ];
}

my $lines = help::learned_tool_lines(1, 'guide');
like($lines, qr/volume:number 0\.\.100 required default=50/,
	'the prompt shows the number slot, its bounds, required marker and default');
like($lines, qr/target:app one-of\(self,all\)/,
	'the prompt shows the closed set');
like($lines, qr/e\.g\. "set it to 40" -> \{"action":"set_volume","target":"self","volume":40\}/,
	'the prompt shows the grounded example beside the action');

my $specs = help::definition_slot_specs({ name => 'x', compiled => {
	kind => 'capability', capability => { slots => { b => { type => 'string' }, a => { type => 'number' } } },
} });
is_deeply([ map { $_->{name} } @$specs ], [qw(a b)], 'the schema is in a stable prompt order');

# The approved row is the author's words/desc, so a program definition shows it
# instead of the compiled step names.
my ($row_args, $row_desc) = help::definition_prompt_facts({
	name   => 'money_brief',
	words  => 'read available money and translate the answer',
	desc   => 'read the available cash, then translate it',
	compiled => {
		kind         => 'program',
		program      => { steps => [ { capability => 'read_available', args => {} } ] },
		capabilities => [ { name => 'read_available', desc => '', slots => {}, surfaces => [ 'guide' ] } ],
	},
});
is($row_desc, 'read the available cash, then translate it',
	'a program definition prefers the approved desc');

my (undef, $word_desc) = help::definition_prompt_facts({
	name   => 'money_brief',
	words  => 'read available money',
	compiled => {
		kind         => 'program',
		program      => { steps => [] },
		capabilities => [ { name => 'read_available', desc => '', slots => {}, surfaces => [ 'guide' ] } ],
	},
});
is($word_desc, 'read available money',
	'and falls back to the approved words before the step summary');

done_testing();
