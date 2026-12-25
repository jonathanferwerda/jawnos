# tests-for: docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    the A4.9 multithreaded-JavaScript slice decision: first-party
#            Workers on the own jawnjs runtime after A4.6, and the skipped
#            SpiderMonkey worker steps.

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
like($engine_doc, qr/SpiderMonkey worker steps are skipped/,
    'A4.9 records that the SpiderMonkey worker steps are skipped');
like($engine_doc, qr/`jawnjs` only, gated on A4\.6/,
    'A4.9 is jawnjs only and gated on A4.6');
like($engine_doc, qr/First-party only\.\*\* A worker is admitted only for `PageTrust::FirstParty`/,
    'workers are first-party only; outside websites get none');
like($engine_doc, qr/Outside websites never get `Worker` or shared\s+memory/,
    'outside websites never get Worker or shared memory');
for my $slice (
    'A4.9.0 — Worker policy, capability gate and message contract',
    'A4.9.1 — Worker host thread: own `jawnjs` runtime, port and terminate',
    'A4.9.2 — Worker globals and script loading under house policy',
    'A4.9.3 — Worker budgets, watchdog and crash containment',
    'A4.9.4 — First-party wiring and the Office parse worker',
    'A4.9.5 (optional decision) — SharedArrayBuffer/Atomics and parallel JS',
) {
    like($engine_doc, qr/\Q$slice\E/, "the roadmap names $slice");
}
like($engine_doc, qr/No\nSpiderMonkey worker step is part of A4\.9/,
    'A4.9 exit excludes any SpiderMonkey worker step');
like($engine_doc, qr/A4\.9 is not an A4 v1 exit gate/,
    'A4.9 is not an A4 v1 exit gate');

like($compat_doc, qr/no SpiderMonkey worker work is planned/,
    'the compatibility matrix says no SpiderMonkey worker work is planned');
like($compat_doc, qr/First-party\nhouse Workers are A4\.9/,
    'the compatibility matrix points Workers at A4.9');
like($compat_doc, qr/outside websites never receive `Worker` or shared memory/,
    'and keeps outside websites off Worker and shared memory');
like($compat_doc, qr/document_parse_worker\.js/,
    'and names the Office parse worker as the first real path');

done_testing();
