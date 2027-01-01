# tests-for: lib/JawnOS/Routes/ lib/JawnOS/Domain/StudioAI.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc9.pm lib/JawnOS/Routes/manager_misc9.pm
# covers:    Studio AI control surface: the model-facing control schema, whole-batch
#            validation, command planning and undo planning, plus Loader registration.
#            The live engine apply + HTTP routes landed with job 00000576; proposed/
#            confirmed batches and server undo tokens are the 00000576 remainder (#645).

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

# --- 1b: HTTP route registration + controller actions (t/58/t/335 shape) ------
my $routes_text = join '', map { read_file($_) } sort glob("$root/lib/JawnOS/Routes/*.pm");
ok(index($routes_text, q{[44048, 'get', '/manager/studio/ai/state', 'action_44048']}) >= 0,
	'GET /manager/studio/ai/state route row is registered');
ok(index($routes_text, q{[44049, 'post', '/manager/studio/ai/command', 'action_44049']}) >= 0,
	'POST /manager/studio/ai/command route row is registered');
ok(index($routes_text, q{[44055, 'post', '/manager/studio/ai/ask', 'action_44055']}) >= 0,
	'POST /manager/studio/ai/ask route row is registered (job 00000645)');

require "$root/lib/JawnOS/Controller/manager_misc9.pm";
ok(Manager->can('action_44048'), 'controller defines action_44048 (ai/state)');
ok(Manager->can('action_44049'), 'controller defines action_44049 (ai/command)');
ok(Manager->can('action_44055'), 'controller defines action_44055 (ai/ask)');
ok(Manager->can('studio_ai_state'), 'studio_ai_state helper exists');
ok(Manager->can('studio_ai_apply_safe'), 'studio_ai_apply_safe helper exists');
ok(Manager->can('studio_ai_before_state'), 'studio_ai_before_state helper exists');

# read-only describe never dies with no engine/socket: schema + honest status
my $state = Manager::studio_ai_state();
is(ref $state, 'HASH', 'studio_ai_state returns a hashref');
is(ref $state->{schema}, 'HASH', 'state carries the control schema');
is($state->{schema}{version}, 1, 'schema version is 1');
ok(exists $state->{transport}, 'state reports transport status');
ok(exists $state->{engine}, 'state reports engine availability');
ok(exists $state->{last_song}, 'state reports last song');
is(ref $state->{last_song}, 'HASH', 'last_song is a hash (empty when none open)');

my $before_state = Manager::studio_ai_before_state();
is(ref $before_state, 'HASH', 'before-state returns a hashref with the engine down');

# safe apply: engine down / deferred lifecycle are structured results, never die
my $r_status = Manager::studio_ai_apply_safe({ op => 'transport', action => 'status' });
is(ref $r_status, 'HASH', 'transport status apply returns a result hash');
ok(exists $r_status->{ok}, 'status result carries an ok flag');

my $r_synth = Manager::studio_ai_apply_safe({ op => 'synth', action => 'all_off' });
is(ref $r_synth, 'HASH', 'synth all_off apply returns a result hash');
ok(exists $r_synth->{ok}, 'synth result carries an ok flag');

my $r_start = Manager::studio_ai_apply_safe({ op => 'transport', action => 'start' });
is(ref $r_start, 'HASH', 'transport start is a structured result, not a crash');
is($r_start->{ok}, 0, 'start/stop lifecycle is not applied by the batch');
like($r_start->{error}, qr{transport|lifecycle|manager/studio/transport}i,
	'lifecycle error names the dedicated transport route');

my $r_drums = Manager::studio_ai_apply_safe({ op => 'drums', action => 'hit' });
is(ref $r_drums, 'HASH', 'drums deferred lifecycle is a structured result');
is($r_drums->{ok}, 0, 'drums audition lifecycle is deferred with an error');

# --- proposed/confirmed batches + undo tokens (job 00000576 remainder) -------
my (undef, $scalar_plan) = subs::studio_ai_plan([{ op => 'param.set', target => 'master', name => 'out.0.gain', value => 0.5 }]);
is(subs::studio_ai_batch_needs_confirm($scalar_plan), 0, 'scalar batch needs no confirm');
my ($cerr, $cplan) = subs::studio_ai_plan([
	{ op => 'transport', action => 'update', synth_clips => { clips => [] } },
]);
is($cerr, undef, 'plan replacement batch plans') or diag $cerr;
is(subs::studio_ai_batch_needs_confirm($cplan), 1, 'whole-plan replacement is confirm-gated');

my $tmp_root = "$root/.president-test-studio-ai-$$";
my $token = subs::studio_ai_pending_put({ kind => 'propose', plan => $cplan }, $tmp_root);
like($token, qr/^stai_[0-9a-f]+$/, 'pending put mints a stai_ token');
my $got = subs::studio_ai_pending_get($token, $tmp_root);
is(ref $got, 'HASH', 'pending get returns the stored payload');
is($got->{kind}, 'propose', 'stored kind round-trips');
is($got->{plan}[0]{op}, 'transport', 'stored plan round-trips');
is(subs::studio_ai_pending_get('stai_deadbeef', $tmp_root), undef, 'unknown token gets nothing');
is(subs::studio_ai_pending_get('../etc/passwd', $tmp_root), undef, 'path-shaped token refused');
is(subs::studio_ai_pending_drop($token, $tmp_root), 1, 'pending drop removes the token');
is(subs::studio_ai_pending_get($token, $tmp_root), undef, 'dropped token is gone (one-shot)');
system('rm', '-rf', '--', $tmp_root);

# ask-bridge extraction (job 00000645): plain answers carry no proposal, a
# STUDIO_COMMANDS line decodes to an array, garbage is reported not guessed.
my ($ans, $cmds, $xerr) = subs::studio_ai_extract_commands('The tempo is 140.');
is($ans, 'The tempo is 140.', 'plain answer passes through');
is($cmds, undef, 'plain answer proposes nothing');
($ans, $cmds, $xerr) = subs::studio_ai_extract_commands("Proposed a tempo change.\nSTUDIO_COMMANDS: [{\"op\":\"transport\",\"action\":\"start\",\"bpm\":140}]");
is($ans, 'Proposed a tempo change.', 'answer text excludes the commands line');
is(ref $cmds, 'ARRAY', 'commands line decodes to an array');
is($cmds->[0]{bpm}, 140, 'decoded command carries bpm');
($ans, $cmds, $xerr) = subs::studio_ai_extract_commands("Try this.\nSTUDIO_COMMANDS: not json");
is($cmds, undef, 'unreadable commands yield no batch');
like($xerr, qr/not readable/, 'unreadable commands are reported');
is(subs::studio_ai_ask_question('  '), '', 'blank ask stays blank');
like(subs::studio_ai_ask_system({ engine => { available => 0 }, last_song => { name => 'Song' } }), qr/Song/, 'ask system prompt carries the song context');

done_testing();
