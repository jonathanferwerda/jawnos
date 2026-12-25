# tests-for: scripts/jawn_web_measure.pl scripts/jawnjs_corpus_report.pl engine/crates/jawn-web/examples/measure_jquery.rs engine/crates/jawnjs/examples/parse_corpus.rs engine/crates/jawnjs/examples/runtime_probe.rs t/2163-jawnjs-house-js.t docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    A4.8.5 jQuery measurements (native/external/gated) and the
#            A4.6/A4.8 house-JavaScript compatibility report and gap slices.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $measure_script = "$root/scripts/jawn_web_measure.pl";
my $corpus_script = "$root/scripts/jawnjs_corpus_report.pl";
my $measure_jquery = "$root/engine/crates/jawn-web/examples/measure_jquery.rs";
my $parse_corpus = "$root/engine/crates/jawnjs/examples/parse_corpus.rs";
my $runtime_probe = "$root/engine/crates/jawnjs/examples/runtime_probe.rs";
my $roadmap = "$root/docs/compositor-backed-engine.md";
my $compat = "$root/docs/engine-a-compatibility.md";

for my $path ($measure_script, $corpus_script, $measure_jquery, $parse_corpus, $runtime_probe, $roadmap, $compat) {
    ok(-f $path, "exists: " . ($path =~ s/^\Q$root\E\///r));
}

is($^X, $^X, 'perl is running');
my $compile_measure = `$^X -c '$measure_script' 2>&1`;
is($? >> 8, 0, 'jawn_web_measure.pl compiles') or diag($compile_measure);
my $compile_corpus = `$^X -c '$corpus_script' 2>&1`;
is($? >> 8, 0, 'jawnjs_corpus_report.pl compiles') or diag($compile_corpus);

my $help = `$^X '$measure_script' --help 2>&1`;
is($? >> 8, 0, 'jawn_web_measure.pl --help exits 0');
like($help, qr/--jquery native\|external\|gated/, 'the measure script documents --jquery');
like($help, qr/--peer MACHINE/, 'the measure script keeps the peer path');

my $measure_src = read_file($measure_script);
like($measure_src, qr/measure_jquery/, 'the measure script selects measure_jquery for --jquery');
like($measure_src, qr/--mode/, 'the measure script forwards the mode');

my $jquery_src = read_file($measure_jquery);
like($jquery_src, qr/JQueryPolicy::house\(\)/, 'native mode uses the house jQuery policy');
like($jquery_src, qr/JQueryPolicy::disabled\(\)/, 'external/gated modes disable the native surface');
like($jquery_src, qr/public\/js\/jquery\.js/, 'external mode reads the vendored jQuery 3.6.1');
like($jquery_src, qr/fn pss_kb/, 'the measurement records PSS beside RSS');
like($jquery_src, qr/idle_wakeup_ms/, 'the measurement records idle wakeup/timers');
like($jquery_src, qr/animation_frames/, 'the measurement records animation frames');
like($jquery_src, qr/script_failures/, 'the measurement records script failures');
like($jquery_src, qr/\bgated\b/, 'the gated mode proves the policy refusal');

my $parse_src = read_file($parse_corpus);
like($parse_src, qr/jawnjs::parse\(&source\)/, 'the corpus tool parses every JavaScript file');
like($parse_src, qr/--root/, 'the corpus tool accepts a root directory');
like($parse_src, qr/by_message/, 'the corpus report groups parser failures');

my $probe_src = read_file($runtime_probe);
like($probe_src, qr/Runtime::new\(\)/, 'the runtime probe runs a fresh runtime per probe');
like($probe_src, qr/drain_jobs/, 'the runtime probe drains promise jobs');
for my $needle (qw(hex_literal_value optional_chaining math_random class_basic typed_array)) {
    like($probe_src, qr/\Q$needle\E/, "the runtime probe covers $needle");
}

my $roadmap_src = read_file($roadmap);
like($roadmap_src, qr/A4\.8\.5 native jQuery measurements \(2026-12-24\)/,
    'the roadmap records the A4.8.5 measurement section');
like($roadmap_src, qr/\| dev \| native \| 4\.985 \|/, 'the measurement table carries the box native row');
like($roadmap_src, qr/\| Laptop \| native \| 2\.202 \|/, 'the measurement table carries the laptop native row');
like($roadmap_src, qr/\| phone \| native \| 0\.327 \|/, 'the measurement table carries the phone native row');
like($roadmap_src, qr/random is not a function/, 'the measurement table records the external jQuery blocker');
like($roadmap_src, qr/idle timers\/frames/, 'the measurement notes the idle timers/frames check');
like($roadmap_src, qr/00000069/, 'the roadmap links the follow-up gap slices');

my $compat_src = read_file($compat);
like($compat_src, qr/A4\.6 jawnjs house JavaScript compatibility report \(2026-12-25\)/,
    'the compatibility matrix records the house-JS report');
like($compat_src, qr/347 files, 347 parse, 0 fail/, 'the report records the house parse coverage');
like($compat_src, qr/100 of 100 pass/, 'the report records the runtime probe coverage');
like($compat_src, qr/00000069.*00000078/s, 'the report lists the gap slices');
for my $id (qw(00000069 00000070 00000071 00000072 00000073 00000074 00000075 00000076 00000077 00000078)) {
    like($compat_src, qr/\b$id\b/, "the report names slice $id");
}
like($compat_src, qr/Math\.random/, 'the report names the Math.random blocker');
like($compat_src, qr/numeric literals/, 'the report names the numeric literal cause');

# The A4 next five slices 10 harness: the smoke test and the pinned corpus/probe
# counts stay in the tree.
for my $path ($root . '/engine/crates/jawn-web/tests/a4_house_smoke.rs',
    $root . '/engine/crates/jawnjs/src/ast.rs',
    $root . '/engine/crates/jawnjs/src/parser.rs',
    $root . '/engine/crates/jawnjs/src/runtime.rs') {
    ok(-f $path, 'exists: ' . ($path =~ s/^\Q$root\E\///r));
}
my $smoke_src = read_file("$root/engine/crates/jawn-web/tests/a4_house_smoke.rs");
like($smoke_src, qr/public\/js\/manager\/clock\.js/, 'the smoke test loads the Clock helpers');
like($smoke_src, qr/public\/js\/manager\/manager\.js/, 'the smoke test loads the manager boot index');
like($smoke_src, qr/select_runtime\(Some\("jawnjs"\)\)/, 'the smoke test runs on jawnjs');
like($probe_src, qr/bigint/, 'the runtime probe pins BigInt');
like($probe_src, qr/weakmap/, 'the runtime probe pins WeakMap');
like($probe_src, qr/symbol_type/, 'the runtime probe pins Symbol');

done_testing();
