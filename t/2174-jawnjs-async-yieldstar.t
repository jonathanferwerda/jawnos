# tests-for: engine/crates/jawnjs/src/ast.rs engine/crates/jawnjs/src/parser.rs engine/crates/jawnjs/src/runtime.rs engine/crates/jawnjs/src/runtime_suspend.rs engine/crates/jawnjs/examples/runtime_probe.rs docs/engine-a-compatibility.md docs/compositor-backed-engine.md
# covers:    A4.6 jawnjs async generators and yield* delegation (job 00000261):
#            YieldStar AST/parser, yield* over generator/custom iterators and
#            array/collection values with next/return/throw delegation, async
#            generator next/return/throw promises with awaited yields and
#            budgets across resumed slices.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $js = "$root/engine/crates/jawnjs/src";
my $ast = read_file("$js/ast.rs");
my $parser = read_file("$js/parser.rs");
my $runtime = read_file("$js/runtime.rs");
my $suspend = read_file("$js/runtime_suspend.rs");
my $probe = read_file("$root/engine/crates/jawnjs/examples/runtime_probe.rs");
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

like($ast, qr/YieldStar\(Box<Expr>\)/, 'the AST distinguishes yield*');
like($parser, qr/Expr::YieldStar/, 'the parser builds YieldStar for yield*');
like($suspend, qr/fn start_yield_star\b/, 'yield* dispatch exists');
like($suspend, qr/fn yield_star_object_step\b/, 'iterator object delegation exists');
like($suspend, qr/fn yield_star_values_step\b/, 'value/array delegation exists');
like($suspend, qr/fn iterator_result\b/, 'iterator result objects are read');
like($ast, qr/OfAwait/, 'the AST distinguishes for await');
like($parser, qr/for await is only valid inside an async function/, 'the parser gates for await on async context');
like($runtime, qr/fn for_await_values\b/, 'the fast path drives for await');
like($suspend, qr/fn start_for_await\b/, 'the CPS loop starts for await');
like($suspend, qr/fn close_for_await\b/, 'break/return/throw close the async iterator');
like($suspend, qr/Symbol\(asyncIterator\)/, 'generators install the asyncIterator/iterator hooks');
like($suspend, qr/fn call_async_generator_method\b/, 'async generator methods exist');
like($suspend, qr/fn drive_async_generator_flow\b/, 'async generators drive on promises');
like($suspend, qr/asyncGeneratorYieldFulfilled/, 'async generator yields await promises');
like($runtime, qr/is_async: bool/, 'generator state records the async kind');
like($runtime, qr/yield_star_delegates_values_return_and_throw/, 'with a sync yield* test');
like($runtime, qr/async_generators_await_yield_and_return_promises/, 'with an async generator test');
like($runtime, qr/async_generator_yield_star_delegation_and_budget/, 'with an async yield*/budget test');
like($runtime, qr/for_await_iterates_async_generators_and_async_iterables/, 'with a for-await iteration test');
like($runtime, qr/for_await_closes_iterator_on_break_throw_and_return/, 'with a for-await close test');
like($runtime, qr/for_await_parses_only_in_async_and_honours_budgets/, 'with a for-await parse/budget test');

like($probe, qr/yield_star_delegation/, 'the probe covers yield* delegation');
like($probe, qr/yield_star_array/, 'the probe covers yield* over arrays');
like($probe, qr/async_generator_method/, 'the probe covers async generator methods');
like($probe, qr/async_generator_start_sync/, 'the probe covers async generator start');
like($probe, qr/for_await_syntax/, 'the probe covers for-await syntax');
like($probe, qr/async_iterator_hooks/, 'the probe covers the asyncIterator/iterator hooks');

for my $doc ([$design, 'design'], [$acceptance, 'acceptance']) {
    like($doc->[0], qr/A4\.6 jawnjs async generators and yield\* delegation landed 2026-12-25/,
        "$doc->[1] records the slice");
    like($doc->[0], qr/A4\.6 jawnjs for-await-of and async iterator protocol landed 2026-12-25/,
        "$doc->[1] records the for-await slice");
}
like($acceptance, qr/102 of 102 pass/, 'the report pins 102/102 runtime probes');

my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
    my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
    $cargo = $on_path ? 'cargo'
        : (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
    skip 'no cargo toolchain on this machine', 7 unless length $cargo;
    local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
    my $manifest = "$root/engine/Cargo.toml";
    my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
    is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($out);
    like($out, qr/yield_star_delegates_values_return_and_throw \.\.\. ok/,
        'the sync yield* test ran');
    like($out, qr/async_generators_await_yield_and_return_promises \.\.\. ok/,
        'the async generator test ran');
    like($out, qr/async_generator_yield_star_delegation_and_budget \.\.\. ok/,
        'the async yield*/budget test ran');
    like($out, qr/for_await_iterates_async_generators_and_async_iterables \.\.\. ok/,
        'the for-await iteration test ran');
    like($out, qr/for_await_closes_iterator_on_break_throw_and_return \.\.\. ok/,
        'the for-await close test ran');
    like($out, qr/for_await_parses_only_in_async_and_honours_budgets \.\.\. ok/,
        'the for-await parse/budget test ran');
}

done_testing();
