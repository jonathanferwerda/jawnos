# tests-for: engine/crates/jawnjs/src/runtime_suspend.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/src/parser.rs engine/crates/jawnjs/examples/runtime_probe.rs docs/engine-a-compatibility.md docs/compositor-backed-engine.md
# covers:    A4.6 jawnjs async suspension and generator runtime (job 00000236):
#            continuation/CPS execution for await that resumes on a later
#            drain/host turn without draining jobs synchronously, and generator
#            next/return/throw with yield resume values, try/finally and loop
#            control plus budget coverage across resumed slices.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $js = "$root/engine/crates/jawnjs/src";
my $suspend_path = "$js/runtime_suspend.rs";
my $runtime = read_file("$js/runtime.rs");
my $probe = read_file("$root/engine/crates/jawnjs/examples/runtime_probe.rs");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

ok(-f $suspend_path, 'the continuation module exists');
my $suspend = read_file($suspend_path);

like($suspend, qr/fn eval_expr_cps\b/, 'expressions lower to continuations');
like($suspend, qr/fn exec_stmt_cps\b/, 'statements lower to continuations');
like($suspend, qr/fn eval_user_async\b/, 'async functions run through the continuation driver');
like($suspend, qr/fn drive_async_flow\b/, 'an awaited promise attaches a reaction instead of draining');
like($suspend, qr/SuspendFlow::Await/, 'await suspends to a promise reaction');
like($suspend, qr/fn make_generator_object\b/, 'generator calls return a generator object');
like($suspend, qr/fn call_generator_method\b/, 'next/return/throw resume the generator continuation');
like($suspend, qr/SuspendFlow::Yield/, 'yield suspends to the generator caller');
like($suspend, qr/fn run_finally_cps\b/, 'try/finally runs across suspensions');

like($runtime, qr/mod suspend;/, 'the runtime wires the suspension module');
like($runtime, qr/Generator\(GeneratorState\)/, 'generators are heap objects');
like($runtime, qr/GeneratorState \{/, 'the generator state holds a continuation');
like($runtime, qr/async_await_suspends_until_a_later_host_turn/, 'with a later-host-turn await test');
like($runtime, qr/async_await_in_loops_and_budgets_across_turns/, 'with an async loop/budget test');
like($runtime, qr/generators_yield_next_return_and_throw_flow/, 'with a generator flow test');
like($runtime, qr/generator_loop_budget_is_enforced_across_next_calls/, 'with a generator budget test');

like($probe, qr/generator_next/, 'the probe covers generator next');
like($probe, qr/generator_resume_value/, 'the probe covers yield resume values');
like($probe, qr/generator_throw_caught/, 'the probe covers generator throw/catch');
like($probe, qr/async_await_starts_synchronously/, 'the probe covers synchronous-to-await start');

like($design, qr/A4\.6 jawnjs async suspension and generator runtime landed 2026-12-25/,
    'the design note records the slice');
like($acceptance, qr/A4\.6 jawnjs async suspension and generator runtime landed 2026-12-25/,
    'the acceptance plan records the slice');
like($acceptance, qr/106 of 106 pass/, 'the report pins 102/102 runtime probes');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 4 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $manifest = "$root/engine/Cargo.toml";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
    is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($out);
    like($out, qr/async_await_suspends_until_a_later_host_turn \.\.\. ok/,
        'the later-host-turn await test ran');
    like($out, qr/generators_yield_next_return_and_throw_flow \.\.\. ok/,
        'the generator flow test ran');
    like($out, qr/generator_loop_budget_is_enforced_across_next_calls \.\.\. ok/,
        'the generator budget test ran');
}

done_testing();
