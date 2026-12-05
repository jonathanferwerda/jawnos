# tests-for: lib/JawnOS/Domain/Compute.pm lib/JawnOS/Manager/Part29.pm perl/help.pl lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Manager/Part28.pm
# covers:    The closed compute evaluator behind the `compute` primitive
#           (arithmetic and precedence, comparisons and booleans, true/false
#           literals, short-circuit and/or, string concatenation, its refusals
#           and input cap), the fingerprint gate around a compute definition, and
#           surface-filtered definition listing: a guide-only definition is not
#           offered to the voice, a voice definition is, and a peer definition
#           needs `:peer`.

use strict;
use warnings;
no warnings 'once';
use utf8;
$| = 1;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;
require 'JawnOS/Manager/Part29.pm';

subs::preload($_) for qw(
	agent_tool_active_definitions agent_tool_active_bindings
	agent_tool_definition_validate capability_lang_hash
	setting_grabber private_reachable_now private_revealed rightNow
	compute_eval
);

package FakeController;
sub new { return bless {}, shift }

package main;

# ---- the evaluator ---------------------------------------------------------
# A definition can add numbers, compare them and join strings; it can never
# reach Perl. Each of these is a whole expression the primitive would run.

my $eval = sub {
	my ($expr) = @_;
	my $r = eval { subs::compute_eval($expr) };
	return ref $r eq 'HASH' ? $r : { ok => 0, error => 'died: ' . $@ };
};

my $seven = $eval->('1+2*3');
ok($seven->{'ok'}, 'arithmetic evaluates');
is($seven->{'value'}, 7, 'and multiplication binds tighter than addition');
is($eval->('(1+2)*3')->{'value'}, 9, 'parentheses regroup');
is($eval->('10-2-3')->{'value'}, 5, 'subtraction associates left');
is($eval->('10/4')->{'value'}, 2.5, 'division yields a float');
is($eval->('7%2')->{'value'}, 1, 'modulo is integer remainder');
is($eval->('-3+1')->{'value'}, -2, 'unary minus applies to the operand');

my $lt = $eval->('1<2');
ok($lt->{'ok'} && $lt->{'type'} eq 'bool', 'a comparison yields a boolean');
is($lt->{'value'}, 1, 'and the true value is 1');
is($lt->{'speech'}, 'true', 'spoken as true');
is($eval->('2>=2')->{'value'}, 1, '>= includes equality');
is($eval->('1==2')->{'value'}, 0, '== compares');
is($eval->('1!=2')->{'value'}, 1, '!= compares');
is($eval->('1<2 and 2<3')->{'value'}, 1, 'and joins two booleans');
is($eval->('1>2 or 3>2')->{'value'}, 1, 'or joins two booleans');
is($eval->('not 1<2')->{'value'}, 0, 'not inverts a boolean');
is($eval->('not 1<2')->{'speech'}, 'false', 'and the spoken form says so');

is($eval->('"foo"+"bar"')->{'value'}, 'foobar', 'strings concatenate with +');
is($eval->('"a"+"b"+"c"')->{'value'}, 'abc', 'concatenation associates left');

my $div0 = $eval->('1/0');
ok(!$div0->{'ok'}, 'division by zero is refused');
like($div0->{'error'} // '', qr/division_by_zero/, 'and named');
my $mod0 = $eval->('5%0');
ok(!$mod0->{'ok'} && ($mod0->{'error'} // '') =~ /division_by_zero/,
	'modulo by zero is refused');

for my $bad (qw(foo foo(1)), '1+bar', 'print 1') {
	my $r = $eval->($bad);
	ok(!$r->{'ok'}, "an identifier or call is refused: $bad");
	like($r->{'error'} // '', qr/identifier_not_allowed/, 'as an identifier');
}

my $type = $eval->('"a"-1');
ok(!$type->{'ok'}, 'mixing a string and a number is a type error');
like($type->{'error'} // '', qr/type_error/, 'and named');

my $trail = $eval->('1 2');
ok(!$trail->{'ok'}, 'two values with no operator are refused');
like($trail->{'error'} // '', qr/trailing_input/, 'as trailing input');

my $long = '1' . ('+1' x 200);
my $capped = $eval->($long);
ok(!$capped->{'ok'}, 'an expression over the cap is refused');
like($capped->{'error'} // '', qr/too_long/, 'as too long');
is($eval->('')->{'ok'}, 0, 'an empty expression is refused');

# ---- boolean literals and short-circuit -----------------------------------
# `true`/`false` are literals of the boolean type. `and`/`or` decide on the
# left and skip evaluating a right side that cannot change the answer; the
# skipped tokens are still parsed and syntax-checked.
my $t = $eval->('true');
ok($t->{'ok'} && $t->{'type'} eq 'bool', 'true is a boolean literal');
is($t->{'value'}, 1, 'and its value is 1');
is($t->{'speech'}, 'true', 'spoken as true');
my $f = $eval->('false');
ok($f->{'ok'} && $f->{'type'} eq 'bool', 'false is a boolean literal');
is($f->{'value'}, 0, 'and its value is 0');
is($f->{'speech'}, 'false', 'spoken as false');

is($eval->('true and false')->{'value'}, 0, 'literals combine with and');
is($eval->('true or false')->{'value'}, 1, 'literals combine with or');
is($eval->('not false')->{'value'}, 1, 'not inverts a literal');

my $and_short = $eval->('false and 1/0');
ok($and_short->{'ok'}, 'and short-circuits: false and 1/0 is not evaluated');
is($and_short->{'value'}, 0, 'and yields false');
is($and_short->{'speech'}, 'false', 'spoken as false');
my $or_short = $eval->('true or 1/0');
ok($or_short->{'ok'}, 'or short-circuits: true or 1/0 is not evaluated');
is($or_short->{'value'}, 1, 'or yields true');
is($or_short->{'speech'}, 'true', 'spoken as true');

is($eval->('false and 1/0 or true')->{'value'}, 1,
	'a skipped branch does not poison a later or');
is($eval->('true or 1/0 and false')->{'value'}, 1,
	'and still binds tighter inside a skipped branch');

my $must_and = $eval->('true and 1/0');
ok(!$must_and->{'ok'} && ($must_and->{'error'} // '') =~ /division_by_zero/,
	'a true left side still evaluates the right');
my $must_or = $eval->('false or 1/0');
ok(!$must_or->{'ok'} && ($must_or->{'error'} // '') =~ /division_by_zero/,
	'a false left side still evaluates the right');

# Precedence is unchanged: not binds tighter than and, and tighter than or.
is($eval->('not false and false')->{'value'}, 0, 'not binds tighter than and');
is($eval->('true or false and false')->{'value'}, 1, 'and binds tighter than or');

# A skipped branch is parsed for syntax even though it is not evaluated.
my $skip_syntax = $eval->('false and (1+');
ok(!$skip_syntax->{'ok'}, 'a malformed skipped branch is still refused');
like($skip_syntax->{'error'} // '', qr/unexpected_end/, 'as an incomplete expression');
ok(!$eval->('false and 1 2')->{'ok'}, 'trailing input in a skipped branch is still refused');

# The literals are keywords, not identifiers, and stay typed.
my $trueish = $eval->('trueish');
ok(!$trueish->{'ok'}, 'a word that merely starts with true is an identifier');
like($trueish->{'error'} // '', qr/identifier_not_allowed/, 'and is refused');
my $bool_math = $eval->('true+1');
ok(!$bool_math->{'ok'}, 'a boolean cannot enter arithmetic');
like($bool_math->{'error'} // '', qr/type_error/, 'as a type error');

# ---- surface-filtered definition listing ----------------------------------
# Four definitions declare different surfaces. The compiler requires guide on
# every one, so `guide` sees them all; each other surface sees only its own.
my @DEFS;
my $reachable = 0;
my $revealed  = 0;
local *subs::agent_tool_active_definitions = sub { return [ @DEFS ] };
local *subs::agent_tool_active_bindings = sub { return [] };
local *subs::setting_grabber = sub { return 'on' };
local *subs::private_reachable_now = sub { return $reachable ? 1 : 0 };
local *subs::private_revealed = sub { return $revealed ? 1 : 0 };
local *subs::rightNow = sub { return 1000 };
local *Manager::media_unlock_device = sub { return 'dev-12345678' };

sub make_def {
	my ($source, %opts) = @_;
	my $v = subs::agent_tool_definition_validate($source, %opts);
	die 'validate failed: ' . join(', ', @{ $v->{'errors'} || [] }) unless $v->{'ok'};
	return {
		name => $v->{'name'}, source => $v->{'source'},
		compiled => $v->{'compiled'}, spec_hash => $v->{'hash'},
	};
}

my $guide_only = make_def('(define-capability (guide_only)'
	. ' (words "guide only") (desc "guide only") (surfaces :guide)'
	. ' (does (say "guide")))');
my $voice_def = make_def('(define-capability (voice_note)'
	. ' (words "voice note") (desc "voice note") (surfaces :voice :guide)'
	. ' (does (say "voice")))');
my $peer_def = make_def('(define-capability (peer_note)'
	. ' (words "peer note") (desc "peer note") (surfaces :peer :guide)'
	. ' (does (say "peer")))');
my $assoc_def = make_def('(define-capability (assoc_note)'
	. ' (words "assoc note") (desc "assoc note") (surfaces :associate :guide)'
	. ' (does (say "assoc")))');
# A legacy/odd row with no compiled surfaces at all is listed nowhere.
my $no_faces = {
	name => 'no_faces',
	compiled => { kind => 'capability', capability => { name => 'no_faces', surfaces => [] } },
};

@DEFS = ($guide_only, $voice_def, $peer_def, $assoc_def, $no_faces);

my $name = sub {
	my ($surface) = @_;
	return { map { ($_->{'name'} // '') => 1 } @{ help::definition_verb_names($surface) } };
};

my $voice = $name->('voice');
ok($voice->{'voice_note'}, 'a voice definition is listed to the voice');
ok(!$voice->{'guide_only'}, 'a guide-only definition is not listed to the voice');
ok(!$voice->{'peer_note'}, 'nor is a peer definition');
ok(!$voice->{'assoc_note'}, 'nor an associate definition');

my $peer = $name->('peer');
ok($peer->{'peer_note'}, 'a peer definition needs and has :peer');
ok(!$peer->{'voice_note'}, 'a voice/guide definition is not listed to the peer');
ok(!$peer->{'guide_only'}, 'a guide-only definition is not listed to the peer');

my $assoc = $name->('associate');
ok($assoc->{'assoc_note'}, 'the associate sees its own definition');
ok(!$assoc->{'guide_only'}, 'and not the guide-only one');

my $guide = $name->('guide');
ok($guide->{'guide_only'}, 'the guide sees its own definition');
ok($guide->{'voice_note'} && $guide->{'peer_note'} && $guide->{'assoc_note'},
	'and every definition that also declares guide');
ok(!$guide->{'no_faces'}, 'a definition with no compiled surfaces is never listed');

my $default = $name->();
ok($default->{'guide_only'}, 'the default surface is the guide');

# The prompt blocks and the allow-list share the same filter.
my $voice_lines = help::learned_tool_lines(1, 'voice');
like($voice_lines, qr/voice_note/, 'the voice prompt lists the voice definition');
unlike($voice_lines, qr/guide_only/, 'and not the guide-only one');
ok(help::live_verb_names('voice')->{'voice_note'}, 'the voice allow-list carries it');
ok(!help::live_verb_names('voice')->{'guide_only'}, 'and refuses the guide-only one');
ok(help::live_verb_names('guide')->{'guide_only'}, 'the guide allow-list carries its own');
ok(help::live_verb_names('peer')->{'peer_note'}, 'the peer allow-list carries its own');
ok(!help::live_verb_names('peer')->{'voice_note'}, 'and not the voice one');

like(help::live_ability_lines('voice'), qr/voice_note/,
	'the live abilities block is surface-filtered too');
unlike(help::live_ability_lines('voice'), qr/guide_only/,
	'and does not name the guide-only definition');

my ($args, $desc) = help::definition_prompt_facts($guide_only, 'voice');
is($desc, '', 'prompt facts for the wrong surface are empty');
($args, $desc) = help::definition_prompt_facts($guide_only, 'guide');
ok(length $desc, 'and present on the definition\'s own surface');

# ---- compute execution through a definition --------------------------------
# The definition declares guide and a compute term; the fingerprint gate stands
# in front of it, and once unlocked the value is the spoken answer.
my $compute_def = make_def('(define-capability (do_math)'
	. ' (words "do math") (desc "do math") (surfaces :guide)'
	. ' (does (compute "1+2*3")))', fingerprint => 1);
@DEFS = ($compute_def);
my $c = FakeController->new;

$reachable = 0;
$revealed = 0;
my $no_fp = Manager::guide_verb_execute($c, { action => 'do_math' });
ok(ref $no_fp eq 'HASH' && !$no_fp->{'ok'}, 'a compute definition is refused without the unlock');
like($no_fp->{'error'} // '', qr/fingerprint/, 'and the refusal names the fingerprint');

$reachable = 1;
$revealed = 0;
my $half = Manager::guide_verb_execute($c, { action => 'do_math' });
ok(ref $half eq 'HASH' && !$half->{'ok'}, 'reachable but not revealed is still refused');

$reachable = 1;
$revealed = 1;
my $ran = Manager::guide_verb_execute($c, { action => 'do_math' });
ok(ref $ran eq 'HASH' && $ran->{'ok'}, 'with the unlock the definition runs');
is($ran->{'speech'}, '7', 'and the computed value is the speech');

done_testing();
