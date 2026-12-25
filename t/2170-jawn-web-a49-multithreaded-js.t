# tests-for: docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    the A4.9 shared-heap multithreaded-JavaScript decision: one
#            jawnjs runtime shared by threads, concurrent callbacks and
#            jawnos.spawn(fn), first-party only, no embedded C/C++ VM.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $engine_doc = read_file("$root/docs/compositor-backed-engine.md");
my $compat_doc = read_file("$root/docs/engine-a-compatibility.md");

like($engine_doc, qr/^##### A4\.9 — Multithreaded JavaScript for first-party pages \(`jawnjs` only, after A4\.6, 2026-12-25\)/m,
    'the roadmap has the A4.9 multithreaded JS slice');
like($engine_doc, qr/One shared heap, not isolates/,
    'A4.9 takes the shared-heap option, not isolates');
like($engine_doc, qr/Callbacks run concurrently and nothing blocks/,
    'callbacks run concurrently without blocking the page');
like($engine_doc, qr/Functions can spawn threads\.\*\* A first party script gets `jawnos\.spawn\(fn,/,
    'a script function can spawn a thread');
like($engine_doc, qr/\n  args\.\.\.\)` returning a thread handle/,
    'and jawnos.spawn returns a thread handle');
like($engine_doc, qr/First-party only\.\*\* Threads and shared globals are admitted only for/,
    'threads are first-party only; outside websites get none');
like($engine_doc, qr/Outside\n  websites never get threads, spawn or shared memory/,
    'outside websites never get threads, spawn or shared memory');
like($engine_doc, qr/Main-thread host functions stay safe/,
    'main-thread-only host functions stay safe across threads');
for my $slice (
    'A4.9.0 — Thread-safe shared value model for `jawnjs`',
    'A4.9.1 — Shared runtime and thread execution contexts',
    'A4.9.2 — `jawnos.spawn` and concurrent callbacks',
    'A4.9.3 — Host boundary across threads',
    'A4.9.4 — GC, budgets and watchdog with shared threads',
    'A4.9.5 — First-party policy, capability gate and Office parse thread',
    'A4.9.6 (if a house need is measured) — SharedArrayBuffer/Atomics and',
) {
    like($engine_doc, qr/\Q$slice\E/, "the roadmap names $slice");
}
like($engine_doc, qr/A4\.9 is not an A4 v1 exit gate/,
    'A4.9 is not an A4 v1 exit gate');
like($engine_doc, qr/A4\.9\.5 first-party policy, capability gate and Office/,
    'the roadmap records the landed A4.9.5 work');
like($engine_doc, qr/PagePolicy::allows_threads_for/,
    'and the origin-bound thread admission');

like($compat_doc, qr/House threads are A4\.9: a shared-heap `jawnjs` runtime/,
    'the compatibility matrix points Workers at the shared-heap A4.9');
like($compat_doc, qr/outside\nwebsites never receive threads, spawn or shared memory/,
    'and keeps outside websites off threads, spawn and shared memory');
like($compat_doc, qr/document_parse_worker\.js/,
    'and names the Office parse worker as the first real path');
like($compat_doc, qr/allows_threads_for/,
    'the compatibility matrix records the A4.9.5 origin gate');
like($engine_doc, qr/A4\.9\.6 decision — SharedArrayBuffer\/Atomics deferred/,
    'the roadmap records the deferred A4.9.6 decision');
like($engine_doc, qr/stays\n  concurrent-callbacks-only/,
    'and keeps the roadmap concurrent-callbacks-only');
like($compat_doc, qr/A4\.9\.6 is deferred/,
    'the compatibility matrix records the deferred A4.9.6 decision');

done_testing();
