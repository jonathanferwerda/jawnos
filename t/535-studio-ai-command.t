# tests-for: lib/JawnOS/Domain/StudioAI.pm lib/JawnOS/Domain/Loader.pm
# covers:    Studio AI control surface: the model-facing control schema, whole-batch
#            validation, command planning and undo planning, plus Loader registration.
#            The live engine apply + HTTP routes are the next slice (job 00000576).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../qa/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Cwd qw(abs_path);

# FindBin, not t/lib's RepoSource: the pre-push guard materialises a new test into a
# scratch directory and runs `perl -c` there, so relative @INC entries cannot load.
my $root = abs_path("$FindBin::Bin/..");

# --- Loader registration (the t/91 domain-sub map) ---------------------------
# The domain map is plain `$DOMAIN_MODULE{$_} = 'Module' for qw(...)` rows, so assert
# the new row where it lives rather than through a parser the guard cannot load.
my $loader_text = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader_text, qr/JawnOS::Domain::StudioAI/, 'Loader maps the StudioAI domain module');
like($loader_text, qr/studio_ai_plan/, 'Loader qw list includes studio_ai_plan');

# --- the pure domain core -----------------------------------------------------
require "$root/lib/JawnOS/Domain/StudioAI.pm";

my $schema = subs::studio_ai_schema();
is(ref $schema, 'HASH', 'schema returns a hashref');
is($schema->{version}, 1, 'schema version is 1');
ok($schema->{ops}{transport}, 'schema advertises transport');
ok($schema->{ops}{'param.set'}, 'schema advertises param.set');
ok($schema->{ops}{synth}, 'schema advertises synth');
ok($schema->{ops}{drums}, 'schema advertises drums');

# transport
my ($e, $c) = subs::studio_ai_validate_command({ op => 'transport', action => 'update', master_values => {} });
is($e, undef, 'transport update carrying master_values is accepted') or diag $e;

($e, $c) = subs::studio_ai_validate_command({ op => 'transport', action => 'start', bpm => 140 });
is($e, undef, 'transport start bpm 140 accepted');
is($c->{bpm}, 140, 'bpm is cleaned to a number');

($e) = subs::studio_ai_validate_command({ op => 'transport', action => 'start', bpm => 0 });
like($e, qr/bpm/, 'bpm 0 rejected');
($e) = subs::studio_ai_validate_command({ op => 'transport', action => 'start', bpm => 'fast' });
like($e, qr/bpm/, 'non-numeric bpm rejected');

($e) = subs::studio_ai_validate_command({ op => 'transport', action => 'start', beats_per_bar => 33 });
like($e, qr/beats_per_bar/, 'beats_per_bar 33 rejected');
($e, $c) = subs::studio_ai_validate_command({ op => 'transport', action => 'start', beats_per_bar => 4 });
is($e, undef, 'beats_per_bar 4 accepted');

($e) = subs::studio_ai_validate_command({ op => 'transport', action => 'start', gain => 1.5 });
like($e, qr/gain/, 'transport gain 1.5 rejected');

($e) = subs::studio_ai_validate_command({ op => 'transport', action => 'start', loop_start => 10, loop_end => 5 });
like($e, qr/loop_end/, 'loop_end <= loop_start rejected');

($e) = subs::studio_ai_validate_command({ op => 'transport', action => 'update', bpm => 140 });
like($e, qr/update needs/, 'update without a plan key rejected (matches studio_transport_fields)');

($e) = subs::studio_ai_validate_command({ op => 'transport', action => 'seek' });
like($e, qr/position/, 'seek without position rejected');

($e) = subs::studio_ai_validate_command({ op => 'transport', action => 'frobnicate' });
like($e, qr/action/, 'bad transport action rejected');

# param.set
($e, $c) = subs::studio_ai_validate_command({ op => 'param.set', target => 'master', name => 'out.0.gain', value => 0.8 });
is($e, undef, 'param.set master accepted');
is($c->{target}, 'master', 'target cleaned');
is($c->{name}, 'out.0.gain', 'name kept');

($e) = subs::studio_ai_validate_command({ op => 'param.set', target => 'bogus', name => 'x', value => 1 });
like($e, qr/target/, 'bad param target rejected');
($e) = subs::studio_ai_validate_command({ op => 'param.set', target => 'listen', name => '   ', value => 1 });
like($e, qr/name/, 'empty param name rejected');
($e) = subs::studio_ai_validate_command({ op => 'param.set', target => 'listen', name => 'x' });
like($e, qr/value/, 'missing param value rejected');
($e) = subs::studio_ai_validate_command({ op => 'param.set', target => 'listen', name => 'x', value => 1, strip => -2 });
like($e, qr/strip/, 'negative strip rejected');

# synth
($e, $c) = subs::studio_ai_validate_command({ op => 'synth', action => 'note', note => 60, velocity => 0.9, on => 1 });
is($e, undef, 'synth note accepted');
is($c->{note}, 60);
is($c->{on}, 1, 'on coerced to 1');

($e) = subs::studio_ai_validate_command({ op => 'synth', action => 'note', note => 128 });
like($e, qr/note/, 'synth note 128 rejected');
($e) = subs::studio_ai_validate_command({ op => 'synth', action => 'note', note => 60, velocity => 2 });
like($e, qr/velocity/, 'synth velocity 2 rejected');
($e) = subs::studio_ai_validate_command({ op => 'synth', action => 'frobnicate' });
like($e, qr/action/, 'bad synth action rejected');

# drums + unknown op
($e, $c) = subs::studio_ai_validate_command({ op => 'drums', action => 'hit' });
is($e, undef, 'drums hit accepted');
($e) = subs::studio_ai_validate_command({ op => 'drums', action => 'explode' });
like($e, qr/action/, 'bad drums action rejected');
($e) = subs::studio_ai_validate_command({ op => 'explode' });
like($e, qr/unknown studio op/, 'unknown op rejected');
($e) = subs::studio_ai_validate_command('not a hash');
like($e, qr/object/, 'non-hash command rejected');

# whole-batch planning
my ($perr, $plan, $idx) = subs::studio_ai_plan([
	{ op => 'transport', action => 'start', bpm => 140 },
	{ op => 'param.set', target => 'master', name => 'out.0.gain', value => 0.8 },
]);
is($perr, undef, 'valid batch plans without error');
is(ref $plan, 'ARRAY', 'plan is an arrayref');
is(scalar @$plan, 2, 'plan has two cleaned ops');
is($idx, undef, 'no error index for a valid batch');

($perr, $plan, $idx) = subs::studio_ai_plan([
	{ op => 'transport', action => 'start', bpm => 140 },
	{ op => 'synth', action => 'note', note => 200 },
]);
like($perr, qr/command 1/, 'batch error names the offending index 1');
is($plan, undef, 'no plan returned when any op is invalid (whole-batch validation)');
is($idx, 1, 'error index is 1');

($perr) = subs::studio_ai_plan({ op => 'transport' });
like($perr, qr/array/, 'non-array batch rejected');

# undo planning: reverse param.set + transport scalar changes from a before-state
my $before = {
	transport => { bpm => 120, gain => 0.5 },
	params    => { 'master::out.0.gain' => 0.3, 'listen:3:loop.bars' => 4 },
};
my $cmds = [
	{ op => 'transport', action => 'start', bpm => 140, gain => 0.9 },
	{ op => 'param.set', target => 'master', name => 'out.0.gain', value => 0.8 },
];
my $rev = subs::studio_ai_reverse($cmds, $before);
is(ref $rev, 'ARRAY', 'reverse plan is an arrayref');

my @rev_param = grep { $_->{op} eq 'param.set' } @$rev;
is(scalar @rev_param, 1, 'one reverse param op');
is($rev_param[0]{value}, 0.3, 'param reverse restores the captured old value');
is($rev_param[0]{name}, 'out.0.gain');
is($rev_param[0]{target}, 'master');

my @rev_trans = grep { $_->{op} eq 'transport' } @$rev;
is(scalar @rev_trans, 1, 'one reverse transport op');
is($rev_trans[0]{bpm}, 120, 'transport reverse restores prior bpm');
is($rev_trans[0]{gain}, 0.5, 'transport reverse restores prior gain');

# strip-qualified param key matches the capture key
my $rev2 = subs::studio_ai_reverse(
	[{ op => 'param.set', target => 'listen', strip => 3, name => 'loop.bars', value => 8 }],
	{ params => { 'listen:3:loop.bars' => 4 } },
);
is($rev2->[0]{value}, 4, 'strip-qualified param reverse restores via listen:3:name key');

# an op with no captured prior value has no reverse (best effort, not invented)
my $rev3 = subs::studio_ai_reverse(
	[{ op => 'param.set', target => 'master', name => 'unseen.param', value => 1 }],
	{ params => {} },
);
is(scalar @$rev3, 0, 'param without a captured prior value produces no reverse op');

done_testing();
